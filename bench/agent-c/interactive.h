/* One input supervisor; the conversation worker alone owns history and SSL. */
#include <poll.h>
#include <sys/prctl.h>

typedef struct InputJob {
	char *text;
	char *request_id;
	bool canceled;
	struct InputJob *steering_head, *steering_tail;
	struct InputJob *next;
} InputJob;
typedef struct {
	pthread_mutex_t mutex;
	pthread_cond_t ready;
	pthread_t reader;
	bool eof, stop, active, canceled;
	unsigned long generation;
	int socket;
	pid_t child;
	InputJob *head, *tail, *steer_head, *steer_tail;
	struct sigaction old_sigint;
	char *request_id;
} Interactive;
static Interactive *g_interactive;
static volatile sig_atomic_t g_interrupt_requested;
static void interactive_sigint(int sig) {
	(void)sig;
	g_interrupt_requested = 1;
}
static void jobs_free(InputJob *job) {
	while (job) {
		InputJob *next = job->next;
		free(job->text);
		free(job->request_id);
		jobs_free(job->steering_head);
		free(job);
		job = next;
	}
}
static bool interactive_canceled(void) {
	Interactive *in = g_interactive;
	if (!in) return false;
	pthread_mutex_lock(&in->mutex);
	bool canceled = in->active && in->canceled;
	pthread_mutex_unlock(&in->mutex);
	return canceled;
}
static void interactive_socket(int fd) {
	Interactive *in = g_interactive;
	if (!in) return;
	pthread_mutex_lock(&in->mutex);
	in->socket = fd;
	if (fd >= 0 && in->active && in->canceled) shutdown(fd, SHUT_RDWR);
	pthread_mutex_unlock(&in->mutex);
}
static void transport_close(int fd) {
	Interactive *in = g_interactive;
	if (in) {
		pthread_mutex_lock(&in->mutex);
		if (in->socket == fd) in->socket = -1;
		close(fd);
		pthread_mutex_unlock(&in->mutex);
	} else close(fd);
}
static void interactive_child(pid_t pid) {
	Interactive *in = g_interactive;
	if (!in) return;
	pthread_mutex_lock(&in->mutex);
	in->child = pid;
	if (pid > 0 && in->active && in->canceled) kill(-pid, SIGKILL);
	pthread_mutex_unlock(&in->mutex);
}
static void interactive_cancel(void) {
	Interactive *in = g_interactive;
	pthread_mutex_lock(&in->mutex);
	if (in->active) {
		in->canceled = true;
		if (in->socket >= 0) shutdown(in->socket, SHUT_RDWR);
		if (in->child > 0) kill(-in->child, SIGKILL);
		fprintf(stderr, "cancel requested for turn %lu\n", in->generation);
	} else fprintf(stderr, "no active turn\n");
	pthread_cond_broadcast(&in->ready);
	pthread_mutex_unlock(&in->mutex);
}
static void enqueue(InputJob **head, InputJob **tail, char *text) {
	InputJob *job = calloc(1, sizeof *job);
	job->text = text;
	if (*tail) (*tail)->next = job;
	else *head = job;
	*tail = job;
}
/* RPC requests are acknowledged by the input supervisor; only the worker
 * mutates session state or emits prompt lifecycle events. */
static bool interactive_rpc(Interactive *in, const char *line) {
	json_error_t parse_error;
	json_t *request = json_loads(line, JSON_REJECT_DUPLICATES, &parse_error);
	json_t *id = json_object_get(request, "id");
	const char *identity = json_string_value(id), *method = json_get_str(request, "method"),
		   *text = json_get_str(request, "text");
	if (!json_is_object(request) || !identity || !*identity || !method || !*method) {
		automation_response(id, false, "request needs nonempty string id and method", NULL);
		json_decref(request);
		return true;
	}
	bool keep = true;
	pthread_mutex_lock(&in->mutex);
	if (!strcmp(method, "state")) {
		size_t queued = 0;
		for (InputJob *job = in->head; job; job = job->next) queued++;
		/* The oldest accepted prompt owns startup controls before the worker wakes. */
		bool busy = in->active || in->head;
		if (!in->active && queued) queued--;
		json_t *state = json_pack("{s:b,s:I,s:s}", "busy", busy, "queued",
					  (json_int_t)queued, "model", g_rpc_model);
		automation_response(id, true, NULL, state);
		json_decref(state);
	} else if (!strcmp(method, "quit")) {
		automation_response(id, true, NULL, NULL);
		keep = false;
	} else if (!strcmp(method, "cancel")) {
		if (!in->active && in->head) {
			in->head->canceled = true;
			automation_response(id, true, NULL, NULL);
		} else if (!in->active) automation_response(id, false, "no active task", NULL);
		else {
			in->canceled = true;
			if (in->socket >= 0) shutdown(in->socket, SHUT_RDWR);
			if (in->child > 0) kill(-in->child, SIGKILL);
			automation_response(id, true, NULL, NULL);
		}
	} else if (!strcmp(method, "prompt") || !strcmp(method, "followup") ||
		   !strcmp(method, "steer")) {
		if (!text || !*text)
			automation_response(id, false, "text must be a nonempty string", NULL);
		else if (!strcmp(method, "steer")) {
			if (!in->active && in->head && !in->head->canceled) {
				enqueue(&in->head->steering_head, &in->head->steering_tail,
					strdup(text));
				automation_response(id, true, NULL, NULL);
			} else if (!in->active || in->canceled)
				automation_response(id, false, "no active task to steer", NULL);
			else {
				enqueue(&in->steer_head, &in->steer_tail, strdup(text));
				automation_response(id, true, NULL, NULL);
			}
		} else {
			enqueue(&in->head, &in->tail, strdup(text));
			in->tail->request_id = strdup(identity);
			automation_response(id, true, NULL, NULL);
		}
	} else automation_response(id, false, "unknown method", NULL);
	pthread_cond_broadcast(&in->ready);
	pthread_mutex_unlock(&in->mutex);
	json_decref(request);
	return keep;
}

/* False means stop reading, after preserving all work queued before /quit. */
static bool interactive_line(Interactive *in, char *line) {
	if (g_rpc_mode) {
		bool keep = interactive_rpc(in, line);
		free(line);
		return keep;
	}
	if (!strcmp(line, "/quit") || !strcmp(line, "/exit")) {
		free(line);
		return false;
	}
	if (!strcmp(line, "/cancel")) {
		interactive_cancel();
		free(line);
		return true;
	}
	bool steer = !strncmp(line, "/steer ", 7);
	bool follow = !strncmp(line, "/followup ", 10);
	if (!strcmp(line, "/steer") || !strcmp(line, "/followup")) {
		fprintf(stderr, "usage: /steer TEXT or /followup TEXT\n");
		free(line);
		return true;
	}
	if (steer || follow) {
		char *text = strdup(line + (steer ? 7 : 10));
		free(line);
		line = text;
	}
	if (!*line) {
		free(line);
		return true;
	}
	pthread_mutex_lock(&in->mutex);
	if (steer && in->active && !in->canceled) enqueue(&in->steer_head, &in->steer_tail, line);
	else enqueue(&in->head, &in->tail, line);
	pthread_cond_broadcast(&in->ready);
	pthread_mutex_unlock(&in->mutex);
	return true;
}
static void *interactive_reader(void *arg) {
	Interactive *in = arg;
	Buf partial = {0}, continued = {0};
	bool accepting = true;
	while (accepting) {
		if (g_interrupt_requested) {
			g_interrupt_requested = 0;
			interactive_cancel();
		}
		pthread_mutex_lock(&in->mutex);
		bool stop = in->stop;
		pthread_mutex_unlock(&in->mutex);
		if (stop) break;
		struct pollfd input = {.fd = STDIN_FILENO, .events = POLLIN};
		int rc = poll(&input, 1, 50);
		if (rc < 0 && errno == EINTR) continue;
		if (rc == 0) continue;
		if (rc < 0) break;
		char chunk[4096];
		ssize_t count = read(STDIN_FILENO, chunk, sizeof chunk);
		if (count < 0 && (errno == EINTR || errno == EAGAIN)) continue;
		if (count <= 0) {
			if (partial.len) buf_append(&continued, partial.p, partial.len);
			if (continued.len) interactive_line(in, strdup(continued.p));
			break;
		}
		for (ssize_t i = 0; i < count && accepting; i++) {
			if (chunk[i] != '\n') {
				buf_append(&partial, chunk + i, 1);
				continue;
			}
			if (partial.len && partial.p[partial.len - 1] == '\r')
				partial.p[--partial.len] = 0;
			bool more =
			    !g_rpc_mode && partial.len && partial.p[partial.len - 1] == '\\';
			if (more) partial.p[--partial.len] = 0;
			if (partial.len) buf_append(&continued, partial.p, partial.len);
			if (more) buf_append(&continued, "\n", 1);
			else {
				accepting = interactive_line(in, strdup(continued.p ?: ""));
				continued.len = 0;
				if (continued.p) continued.p[0] = 0;
			}
			partial.len = 0;
			if (partial.p) partial.p[0] = 0;
		}
	}
	buf_release(&partial);
	buf_release(&continued);
	pthread_mutex_lock(&in->mutex);
	in->eof = true;
	pthread_cond_broadcast(&in->ready);
	pthread_mutex_unlock(&in->mutex);
	/* EOF stops accepting work, but SIGINT must still cancel queued active work. */
	for (;;) {
		if (g_interrupt_requested) {
			g_interrupt_requested = 0;
			interactive_cancel();
		}
		pthread_mutex_lock(&in->mutex);
		bool stop = in->stop;
		pthread_mutex_unlock(&in->mutex);
		if (stop) break;
		struct timespec tick = {0, 50000000};
		nanosleep(&tick, NULL);
	}
	return NULL;
}
static bool interactive_start(Interactive *in) {
	memset(in, 0, sizeof *in);
	in->socket = -1;
	pthread_mutex_init(&in->mutex, NULL);
	pthread_cond_init(&in->ready, NULL);
	g_interactive = in;
	g_interrupt_requested = 0;
	struct sigaction action = {0};
	action.sa_handler = interactive_sigint;
	sigemptyset(&action.sa_mask);
	sigaction(SIGINT, &action, &in->old_sigint);
	/* Reap killed shell descendants as well as their immediate parent. */
	prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0);
	if (pthread_create(&in->reader, NULL, interactive_reader, in)) {
		sigaction(SIGINT, &in->old_sigint, NULL);
		g_interactive = NULL;
		pthread_mutex_destroy(&in->mutex);
		pthread_cond_destroy(&in->ready);
		return false;
	}
	return true;
}
static void interactive_finish(void) {
	Interactive *in = g_interactive;
	if (!in) return;
	pthread_mutex_lock(&in->mutex);
	/* Any steering arriving outside an agent request becomes a normal prompt. */
	if (in->steer_head) {
		if (in->canceled) jobs_free(in->steer_head);
		else {
			in->steer_tail->next = in->head;
			in->head = in->steer_head;
			if (!in->tail) in->tail = in->steer_tail;
		}
		in->steer_head = in->steer_tail = NULL;
	}
	in->active = false;
	in->canceled = false;
	pthread_mutex_unlock(&in->mutex);
}
static char *interactive_next(Interactive *in) {
	interactive_finish();
	if (!g_rpc_mode && isatty(STDIN_FILENO)) { theme_write(stderr, 0, "> ", 2); }
	pthread_mutex_lock(&in->mutex);
	while (!in->head && !in->eof) pthread_cond_wait(&in->ready, &in->mutex);
	InputJob *job = in->head;
	if (job) {
		in->head = job->next;
		if (!in->head) in->tail = NULL;
		in->active = true;
		in->canceled = job->canceled;
		in->steer_head = job->steering_head;
		in->steer_tail = job->steering_tail;
		job->steering_head = job->steering_tail = NULL;
		in->generation++;
		free(in->request_id);
		in->request_id = job->request_id;
		job->request_id = NULL;
		if (g_rpc_mode) g_event_request_id = in->request_id;
	}
	pthread_mutex_unlock(&in->mutex);
	if (!job) return NULL;
	char *text = job->text;
	free(job);
	return text;
}
/* Atomically settle or collect steering: a late steer cannot fall between the
 * final-answer check and transitioning to idle. */
static InputJob *interactive_steering(bool settle) {
	Interactive *in = g_interactive;
	if (!in) return NULL;
	pthread_mutex_lock(&in->mutex);
	InputJob *jobs = NULL;
	if (!in->canceled) {
		jobs = in->steer_head;
		in->steer_head = in->steer_tail = NULL;
		if (settle && !jobs) in->active = false;
	}
	pthread_mutex_unlock(&in->mutex);
	return jobs;
}
static void interactive_stop(Interactive *in) {
	pthread_mutex_lock(&in->mutex);
	in->stop = true;
	pthread_mutex_unlock(&in->mutex);
	pthread_join(in->reader, NULL);
	sigaction(SIGINT, &in->old_sigint, NULL);
	g_interactive = NULL;
	jobs_free(in->head);
	jobs_free(in->steer_head);
	free(in->request_id);
	g_event_request_id = "cli";
	pthread_mutex_destroy(&in->mutex);
	pthread_cond_destroy(&in->ready);
}
