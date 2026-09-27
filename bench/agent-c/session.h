/* Native conversation persistence. Included after the typed-history codec. */
#include <limits.h>
#include <sys/file.h>

typedef struct {
	char *path;
	int lock;
	bool exists;
} Session;

static bool g_context_files = true;

static bool session_error(const char *what) {
	fprintf(stderr, "session: %s\n", what);
	return false;
}

/* Do not follow a session-file symlink. Canonicalize its parent so alternate
 * spellings share a stable lock even while atomic saves replace the inode. */
static char *session_path(const char *path) {
	char *copy = strdup(path), *slash = strrchr(copy, '/');
	const char *name = slash ? slash + 1 : copy;
	if (!*name || !strcmp(name, ".") || !strcmp(name, "..")) {
		free(copy);
		return NULL;
	}
	char *base = strdup(name);
	if (slash) *slash = 0;
	char *parent = realpath(slash ? (*copy ? copy : "/") : ".", NULL);
	char *result = parent ? str_fmt("%s/%s", parent, base) : NULL;
	free(copy);
	free(base);
	free(parent);
	return result;
}

static bool session_open(Session *s, const char *path, bool resume) {
	s->lock = -1;
	s->path = session_path(path);
	if (!s->path) return session_error("invalid path or missing parent directory");
	char *lockpath = str_fmt("%s.lock", s->path);
	s->lock = open(lockpath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
	free(lockpath);
	if (s->lock < 0 || flock(s->lock, LOCK_EX | LOCK_NB))
		return session_error("cannot acquire session lock (another process may own it)");
	if (fchmod(s->lock, 0600)) return session_error("cannot protect lock file");
	struct stat st;
	int rc = lstat(s->path, &st);
	if (resume) {
		if (rc || !S_ISREG(st.st_mode))
			return session_error("resume requires a regular session file");
		s->exists = true;
	} else if (!rc || errno != ENOENT) {
		return session_error("new session path already exists or cannot be inspected");
	}
	return true;
}

static void session_close(Session *s) {
	if (s->lock >= 0) close(s->lock);
	/* Keep the sidecar inode: unlinking it would allow two independent locks. */
	free(s->path);
}

static json_t *session_document(const History *h, const char *cwd, const char *model) {
	json_t *document = json_pack("{s:i,s:s,s:s,s:o}", "version", 1, "cwd", cwd, "model", model,
				     "messages", history_to_json(h));
	if (h->summary && *h->summary) {
		json_object_set_new(document, "summary", json_string(h->summary));
		json_object_set_new(document, "summary_through",
				    json_integer((json_int_t)h->summary_through));
	}
	return document;
}

static bool session_write(Session *s, const History *h, const char *cwd, const char *model) {
	if (!s || !s->path) return true;
	char *temp = str_fmt("%s.tmp.XXXXXX", s->path);
	int fd = mkostemp(temp, O_CLOEXEC);
	if (fd < 0) {
		free(temp);
		return session_error("cannot create atomic save");
	}
	json_t *doc = session_document(h, cwd, model);
	bool ok = !fchmod(fd, 0600) && !json_dumpfd(doc, fd, JSON_INDENT(2)) && !fsync(fd);
	json_decref(doc);
	if (close(fd)) ok = false;
	if (ok) {
		if (s->exists) ok = !rename(temp, s->path);
		else ok = !link(temp, s->path); /* create/export never replaces a target */
	}
	unlink(temp);
	free(temp);
	if (!ok) return session_error("atomic save failed; original file preserved");
	s->exists = true;
	char *parent = strdup(s->path), *slash = strrchr(parent, '/');
	if (slash) *slash = 0;
	int dirfd = open(*parent ? parent : "/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	free(parent);
	if (dirfd >= 0) {
		fsync(dirfd);
		close(dirfd);
	}
	return true;
}

static bool session_export(const char *path, const History *h, const char *cwd, const char *model) {
	Session s = {.lock = -1};
	bool ok = session_open(&s, path, false) && session_write(&s, h, cwd, model);
	session_close(&s);
	return ok;
}

/* Validate the entire transcript before importing anything or allowing a save.
 * Calls and results must form contiguous, complete groups with unique IDs. */
static bool history_validate(json_t *messages) {
	if (!json_is_array(messages) || !json_array_size(messages)) return false;
	json_t *pending = json_object(), *seen = json_object();
	bool ok = true;
	size_t i;
	json_t *m;
	json_array_foreach(messages, i, m) {
		const char *role = json_get_str(m, "role");
		json_t *content = json_object_get(m, "content");
		json_t *calls = json_object_get(m, "tool_calls");
		const char *id = json_get_str(m, "tool_call_id");
		if (!json_is_object(m) || !role ||
		    (content && !json_is_string(content) && !json_is_null(content))) {
			ok = false;
			break;
		}
		if ((!strcmp(role, "system") && i != 0) || (i == 0 && strcmp(role, "system"))) {
			ok = false;
			break;
		}
		if (!strcmp(role, "tool")) {
			if (!id || !json_object_get(pending, id) || !json_is_string(content) ||
			    calls) {
				ok = false;
				break;
			}
			json_object_del(pending, id);
			continue;
		}
		if (json_object_size(pending) || id || json_object_get(m, "tool_call_id")) {
			ok = false;
			break;
		}
		if (strcmp(role, "system") && strcmp(role, "user") && strcmp(role, "assistant")) {
			ok = false;
			break;
		}
		if (strcmp(role, "assistant")) {
			if (!json_is_string(content) || calls) {
				ok = false;
				break;
			}
			continue;
		}
		if (calls && (!json_is_array(calls) || !json_array_size(calls))) {
			ok = false;
			break;
		}
		if (!calls && !json_is_string(content)) {
			ok = false;
			break;
		}
		size_t j;
		json_t *call;
		json_array_foreach(calls, j, call) {
			json_t *fn = json_object_get(call, "function");
			const char *cid = json_get_str(call, "id"),
				   *type = json_get_str(call, "type");
			const char *name = json_get_str(fn, "name"),
				   *args = json_get_str(fn, "arguments");
			if (!cid || !*cid || !type || strcmp(type, "function") || !name || !*name ||
			    !args || json_object_get(seen, cid)) {
				ok = false;
				break;
			}
			json_error_t err;
			json_t *parsed = json_loads(args, JSON_REJECT_DUPLICATES, &err);
			bool object_args = json_is_object(parsed);
			json_decref(parsed);
			if (!object_args) {
				ok = false;
				break;
			}
			json_object_set_new(pending, cid, json_true());
			json_object_set_new(seen, cid, json_true());
		}
		if (!ok) break;
	}
	if (json_object_size(pending)) ok = false;
	json_decref(pending);
	json_decref(seen);
	return ok;
}

static void history_import(History *h, json_t *messages) {
	size_t i;
	json_t *m;
	json_array_foreach(messages, i, m) {
		const char *role = json_get_str(m, "role");
		Role r = !strcmp(role, "system") ? ROLE_SYSTEM
			 : !strcmp(role, "user") ? ROLE_USER
			 : !strcmp(role, "tool") ? ROLE_TOOL
						 : ROLE_ASSISTANT;
		MsgRec *dst = history_push(h, r);
		const char *content = json_get_str(m, "content"),
			   *id = json_get_str(m, "tool_call_id");
		if (content) dst->content = arena_strdup(h->arena, content);
		if (id) dst->tool_call_id = arena_strdup(h->arena, id);
		json_t *calls = json_object_get(m, "tool_calls");
		dst->ncalls = json_array_size(calls);
		if (dst->ncalls)
			dst->calls = arena_alloc(h->arena, dst->ncalls * sizeof *dst->calls);
		for (size_t j = 0; j < dst->ncalls; j++) {
			json_t *c = json_array_get(calls, j), *fn = json_object_get(c, "function");
			dst->calls[j] =
			    (CallRec){arena_strdup(h->arena, json_get_str(c, "id")),
				      arena_strdup(h->arena, json_get_str(fn, "name")),
				      arena_strdup(h->arena, json_get_str(fn, "arguments"))};
		}
	}
}

static bool session_load(Session *s, History *h, const char *cwd, char **model) {
	int fd = open(s->path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
	if (fd < 0) return session_error("cannot open session");
	struct stat st;
	if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size > 64 * 1024 * 1024) {
		close(fd);
		return session_error("invalid or oversized session file");
	}
	json_error_t error;
	json_t *doc = json_loadfd(fd, JSON_REJECT_DUPLICATES, &error);
	close(fd);
	const char *saved_cwd = json_get_str(doc, "cwd"), *saved_model = json_get_str(doc, "model");
	json_t *version = json_object_get(doc, "version"),
	       *messages = json_object_get(doc, "messages");
	bool valid = json_is_object(doc) && json_is_integer(version) &&
		     json_integer_value(version) == 1 && saved_cwd && !strcmp(saved_cwd, cwd) &&
		     saved_model && *saved_model && history_validate(messages);
	json_t *summary = json_object_get(doc, "summary"),
	       *through = json_object_get(doc, "summary_through");
	size_t cut = 0;
	if (summary || through) {
		valid = valid && json_is_string(summary) && json_is_integer(through);
		if (valid) {
			json_int_t index = json_integer_value(through);
			const char *text = json_string_value(summary);
			if (!*text) valid = index == 0;
			else {
				valid = index >= 2 && (uint64_t)index < json_array_size(messages);
				if (valid) {
					cut = (size_t)index;
					const char *role =
					    json_get_str(json_array_get(messages, cut), "role");
					valid = role && !strcmp(role, "user");
				}
			}
		}
	}
	if (!valid) {
		json_decref(doc);
		return session_error(
		    "invalid version, cwd, model, transcript or summary metadata; file unchanged");
	}
	history_import(h, messages);
	if (cut) {
		h->summary = arena_strdup(h->arena, json_string_value(summary));
		h->summary_through = cut;
	}
	*model = strdup(saved_model);
	json_decref(doc);
	return true;
}

/* Root-to-cwd ordering makes increasingly local project instructions explicit.
 * Resume uses the saved system prompt, keeping the original context snapshot. */
static char *context_prompt(const char *cwd) {
	Buf b = {0};
	buf_append(&b, SYSTEM_PROMPT, strlen(SYSTEM_PROMPT));
	if (!g_context_files) return b.p;
	char *dir = strdup(cwd);
	size_t len = strlen(dir);
	for (size_t i = 1; i <= len; i++) {
		if (i != 1 && i != len && dir[i] != '/') continue;
		char saved = dir[i];
		dir[i] = 0;
		char *path = str_fmt("%s%sAGENTS.md", dir, i == 1 ? "" : "/");
		dir[i] = saved;
		FILE *f = fopen(path, "re");
		if (f) {
			struct stat st;
			if (fstat(fileno(f), &st) || !S_ISREG(st.st_mode) ||
			    st.st_size > 1024 * 1024) {
				fprintf(stderr, "context: invalid or oversized %s\n", path);
				fclose(f);
				free(path);
				free(dir);
				buf_release(&b);
				return NULL;
			}
			char *label = str_fmt("\n\nProject instructions from %s:\n", path);
			buf_append(&b, label, strlen(label));
			free(label);
			char chunk[4096];
			size_t n, total = 0;
			while ((n = fread(chunk, 1, sizeof chunk, f))) {
				total += n;
				if (total > 1024 * 1024 || memchr(chunk, '\0', n)) break;
				buf_append(&b, chunk, n);
			}
			bool ok = !ferror(f) && !n;
			fclose(f);
			if (!ok) {
				fprintf(stderr, "context: cannot read %s\n", path);
				free(path);
				free(dir);
				buf_release(&b);
				return NULL;
			}
		} else if (errno != ENOENT && errno != ENOTDIR) {
			fprintf(stderr, "context: cannot open %s: %s\n", path, strerror(errno));
			free(path);
			free(dir);
			buf_release(&b);
			return NULL;
		}
		free(path);
	}
	free(dir);
	json_t *valid = json_string(b.p);
	if (!valid) {
		buf_release(&b);
		session_error("AGENTS.md must contain UTF-8 text");
		return NULL;
	}
	json_decref(valid);
	return b.p;
}
