/* minagent-c: an agent is HTTP + tool calling + JSON. This is that claim, in C.
 *
 * Contract: bench/spec/ (tools.json, system-prompt.txt) plus bench/minimal-go
 * semantics with the v2 features from UPGRADE.md — the edit tool (F6),
 * deterministic history compaction (F5, §7 ruling), and the OPENROUTER_URL
 * conformance hook (§6).
 *
 * Ownership convention: a function documented as returning an OWNED value
 * transfers ownership to the caller (release with free() or json_decref());
 * everything else is borrowed and must not be released. jansson calls follow
 * jansson's own convention: *_new variants steal the reference passed in.
 *
 * Error style: early return. Each function releases what it owns before
 * returning; nothing relies on goto chains.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <jansson.h>
#include <malloc.h>
#include <netdb.h>
#include <openssl/ssl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#define DEFAULT_HOST "openrouter.ai"
#define DEFAULT_PATH "/api/v1/chat/completions"
#define SYSTEM_PROMPT                                                                              \
	"You are a coding agent. Use the tools to inspect and edit files in the working "          \
	"directory. When the task is done, reply with a short summary and no tool call."
#define DEFAULT_MODEL      "stealth/ox-alpha"
#define MAX_TURNS          20
#define MAX_RETRIES        8
#define TOOL_RESULT_CAP    30000  /* bytes of tool output sent back to the model */
#define ARGS_TRACE_CAP     120    /* bytes of tool arguments echoed to stderr */
#define COMPACT_BUDGET     120000 /* F5: budget-metric bytes that trigger step 2 */
#define COMPACT_TOOL_CAP   500    /* F5 step 1: old tool results shrink to this */
#define COMPACT_KEEP_LAST  6      /* F5: messages at the tail that are never touched */
#define COMPACT_MARK       "[compacted: earlier turns removed]"
#define IO_TIMEOUT_SECONDS 180

/* Endpoint, overridable via OPENROUTER_URL (conformance hook, UPGRADE.md §6). */
static char g_host[256] = DEFAULT_HOST; /* name for DNS and SNI */
static char g_port[16] = "443";
static char g_hosthdr[280] = DEFAULT_HOST; /* authority as given, for the Host header */
static const char *g_path = DEFAULT_PATH;
static bool g_tls = true;

static SSL_CTX *g_ssl_ctx;          /* owned; released in mem_report() */
static json_t *g_history, *g_tools; /* owned; released in mem_report() */

/* Parses scheme://host[:port][/path] into the g_* endpoint fields.
 * `url` must outlive the process (it is the environment string). */
static void endpoint_parse(const char *url) {
	if (!strncmp(url, "http://", 7)) {
		g_tls = false;
		url += 7;
		strcpy(g_port, "80");
	} else if (!strncmp(url, "https://", 8)) {
		g_tls = true;
		url += 8;
		strcpy(g_port, "443");
	}
	const char *slash = strchrnul(url, '/');
	g_path = *slash ? slash : "/";
	snprintf(g_hosthdr, sizeof g_hosthdr, "%.*s", (int)(slash - url), url);
	char *colon = strchr(g_hosthdr, ':');
	if (colon) snprintf(g_port, sizeof g_port, "%s", colon + 1);
	snprintf(g_host, sizeof g_host, "%.*s",
		 colon ? (int)(colon - g_hosthdr) : (int)strlen(g_hosthdr), g_hosthdr);
}

/* ---- small helpers ---- */

/* Growable byte buffer; buf.p is owned by the holder and always
 * NUL-terminated, so it doubles as a C string. */
typedef struct {
	char *p;
	size_t len, cap;
} Buf;

static void buf_append(Buf *b, const void *data, size_t n) {
	if (b->len + n + 1 > b->cap) {
		b->cap = b->cap ? b->cap : 8192;
		while (b->cap < b->len + n + 1) b->cap *= 2;
		b->p = realloc(b->p, b->cap);
	}
	memcpy(b->p + b->len, data, n);
	b->p[b->len += n] = 0;
}

/* Owned printf-style string. */
static char *str_fmt(const char *fmt, ...) {
	va_list ap;
	char *s = NULL;
	va_start(ap, fmt);
	if (vasprintf(&s, fmt, ap) < 0) s = strdup("error");
	va_end(ap);
	return s;
}

/* Owned copy of `s`, capped at `cap` bytes plus a "...[tag]" suffix when cut.
 * The cut backs off to a UTF-8 boundary so the result stays valid. */
static char *str_trunc(const char *s, size_t cap, const char *tag) {
	if (strlen(s) <= cap) return strdup(s);
	while (cap && ((unsigned char)s[cap] & 0xC0) == 0x80) cap--;
	return str_fmt("%.*s...[%s]", (int)cap, s, tag);
}

/* Owned json string that never fails: invalid UTF-8 degrades to '?'. */
static json_t *json_str_lossy(const char *s) {
	json_t *j = json_string(s);
	if (j) return j;
	char *clean = strdup(s);
	for (char *p = clean; *p; p++)
		if ((unsigned char)*p >= 0x80) *p = '?';
	j = json_string(clean);
	free(clean);
	return j;
}

/* Borrowed string field of a json object, or NULL. */
static const char *json_get_str(const json_t *obj, const char *key) {
	return json_string_value(json_object_get(obj, key));
}

/* ---- HTTP/1.1 over TLS, by hand ---- */

/* Decodes a Transfer-Encoding: chunked body from [p, p+len) into `out`.
 * The source buffer is NUL-terminated overall, so strtoul cannot run away;
 * a truncated tail is copied as-is and left for the JSON decoder to reject. */
static void chunked_decode(const char *p, size_t len, Buf *out) {
	const char *end = p + len;
	while (p < end) {
		unsigned long n = strtoul(p, NULL, 16);
		const char *nl = memmem(p, (size_t)(end - p), "\r\n", 2);
		if (!nl || n == 0) return;
		p = nl + 2;
		if ((size_t)(end - p) < n) n = (unsigned long)(end - p);
		buf_append(out, p, n);
		p += n + 2; /* chunk data + trailing CRLF */
	}
}

/* Owned connected socket to g_host:g_port with I/O timeouts, or -1. */
static int tcp_connect(void) {
	struct addrinfo hints = {0}, *res = NULL;
	hints.ai_socktype = SOCK_STREAM;
	if (getaddrinfo(g_host, g_port, &hints, &res)) return -1;
	int fd = -1;
	for (const struct addrinfo *ai = res; ai && fd < 0; ai = ai->ai_next) {
		fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
		if (fd < 0) continue;
		const struct timeval tv = {IO_TIMEOUT_SECONDS, 0};
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
		if (connect(fd, ai->ai_addr, ai->ai_addrlen)) {
			close(fd);
			fd = -1;
		}
	}
	freeaddrinfo(res);
	return fd;
}

/* Plain-HTTP request/response over `fd` (only for the OPENROUTER_URL mock
 * hook): write all of `req`, read to EOF into `out`. 0 on success. */
static int plain_exchange(int fd, const char *req, size_t reqlen, Buf *out) {
	size_t off = 0;
	ssize_t n = 1;
	char tmp[16384];
	while (off < reqlen && (n = write(fd, req + off, reqlen - off)) > 0) off += (size_t)n;
	while (n > 0 && (n = read(fd, tmp, sizeof tmp)) > 0) buf_append(out, tmp, (size_t)n);
	return n == 0 ? 0 : -1;
}

/* Same over TLS, with SNI and certificate + hostname verification.
 * 0 on success — including an unclean EOF after data arrived, which a
 * truncated body turns into a JSON decode failure retried upstream. */
static int tls_exchange(int fd, const char *req, size_t reqlen, Buf *out) {
	SSL *ssl = SSL_new(g_ssl_ctx);
	SSL_set_tlsext_host_name(ssl, g_host);
	SSL_set1_host(ssl, g_host);
	SSL_set_fd(ssl, fd);
	int rc = -1;
	if (SSL_connect(ssl) == 1) {
		size_t off = 0;
		int n = 1;
		char tmp[16384];
		while (off < reqlen && (n = SSL_write(ssl, req + off, (int)(reqlen - off))) > 0)
			off += (size_t)n;
		while (n > 0 && (n = SSL_read(ssl, tmp, sizeof tmp)) > 0)
			buf_append(out, tmp, (size_t)n);
		int err = SSL_get_error(ssl, n);
		if (err == SSL_ERROR_ZERO_RETURN || (err == SSL_ERROR_SYSCALL && out->len > 0))
			rc = 0;
	}
	SSL_free(ssl);
	return rc;
}

/* POSTs `body` to the configured endpoint. Returns the OWNED response body
 * (chunked transfer decoded) and sets *status, or NULL on any transport
 * error. Connection: close per request keeps the framing trivial. */
static char *api_post(const char *key, const char *body, int *status) {
	Buf req = {0}, raw = {0};
	char *hdr = str_fmt("POST %s HTTP/1.1\r\nHost: %s\r\n"
			    "Authorization: Bearer %s\r\nContent-Type: application/json\r\n"
			    "Content-Length: %zu\r\nConnection: close\r\n\r\n",
			    g_path, g_hosthdr, key, strlen(body));
	buf_append(&req, hdr, strlen(hdr));
	buf_append(&req, body, strlen(body));
	free(hdr);
	int fd = tcp_connect(), rc = -1;
	if (fd >= 0) {
		rc = g_tls ? tls_exchange(fd, req.p, req.len, &raw)
			   : plain_exchange(fd, req.p, req.len, &raw);
		close(fd);
	}
	free(req.p);
	if (rc != 0 || raw.len == 0) {
		free(raw.p);
		return NULL;
	}
	char *headers_end = memmem(raw.p, raw.len, "\r\n\r\n", 4);
	if (!headers_end || sscanf(raw.p, "HTTP/%*s %d", status) != 1) {
		free(raw.p);
		return NULL;
	}
	const char *body_start = headers_end + 4;
	size_t body_len = raw.len - (size_t)(body_start - raw.p);
	*headers_end = 0; /* the headers are now a C string */
	Buf out = {0};
	if (strcasestr(raw.p, "transfer-encoding:") && strcasestr(raw.p, "chunked"))
		chunked_decode(body_start, body_len, &out);
	else buf_append(&out, body_start, body_len);
	if (!out.p) buf_append(&out, "", 0);
	free(raw.p);
	return out.p;
}

/* ---- tools ---- */

/* Runs `cmd` via bash -c in `cwd`. Owned combined stdout+stderr; a nonzero
 * exit is reported in-band with an "exit error:" prefix, as the Go original
 * formats it. */
static char *tool_bash(const char *cwd, const char *cmd) {
	int fds[2];
	if (pipe(fds)) return strdup("error: pipe failed");
	pid_t pid = fork();
	if (pid == 0) {
		if (chdir(cwd)) _exit(127);
		dup2(fds[1], 1);
		dup2(fds[1], 2);
		close(fds[0]);
		close(fds[1]);
		execlp("bash", "bash", "-c", cmd, (char *)NULL);
		_exit(127);
	}
	close(fds[1]);
	Buf b = {0};
	char tmp[8192];
	ssize_t n;
	while ((n = read(fds[0], tmp, sizeof tmp)) > 0) buf_append(&b, tmp, (size_t)n);
	close(fds[0]);
	int st = 0;
	waitpid(pid, &st, 0);
	if (!b.p) buf_append(&b, "", 0);
	if (!st) return b.p;
	char *r = WIFEXITED(st) ? str_fmt("exit error: exit status %d\n%s", WEXITSTATUS(st), b.p)
				: str_fmt("exit error: signal %d\n%s", st & 0x7f, b.p);
	free(b.p);
	return r;
}

/* Owned contents of cwd/rel (with *len when wanted), or NULL with errno set. */
static char *file_read(const char *cwd, const char *rel, size_t *len) {
	char *path = str_fmt("%s/%s", cwd, rel);
	FILE *f = fopen(path, "rb");
	free(path);
	if (!f) return NULL;
	Buf b = {0};
	char tmp[8192];
	size_t n;
	buf_append(&b, "", 0);
	while ((n = fread(tmp, 1, sizeof tmp, f)) > 0) buf_append(&b, tmp, n);
	fclose(f);
	if (len) *len = b.len;
	return b.p;
}

/* Replaces cwd/rel with `data`. 0 on success, -1 with errno set. */
static int file_write(const char *cwd, const char *rel, const char *data, size_t n) {
	char *path = str_fmt("%s/%s", cwd, rel);
	FILE *f = fopen(path, "wb");
	free(path);
	if (!f) return -1;
	size_t written = fwrite(data, 1, n, f);
	return (fclose(f) || written != n) ? -1 : 0;
}

/* F6: replaces the single exact occurrence of `old` in cwd/rel with `new_`.
 * Owned result string; 0 or >1 occurrences are reported as errors in-band. */
static char *tool_edit(const char *cwd, const char *rel, const char *old, const char *new_) {
	size_t flen, oldlen = strlen(old);
	char *contents = file_read(cwd, rel, &flen);
	if (!contents) return str_fmt("error: %s: %s", rel, strerror(errno));
	int count = 0;
	char *hit = NULL;
	if (oldlen)
		for (char *q = contents; (q = strstr(q, old)); q += oldlen)
			if (!count++) hit = q;
	if (count != 1) {
		free(contents);
		return count ? str_fmt("error: old_string is not unique (%d matches)", count)
			     : strdup("error: old_string not found");
	}
	Buf b = {0};
	buf_append(&b, contents, (size_t)(hit - contents));
	buf_append(&b, new_, strlen(new_));
	buf_append(&b, hit + oldlen, flen - (size_t)(hit - contents) - oldlen);
	free(contents);
	int rc = file_write(cwd, rel, b.p, b.len);
	free(b.p);
	return rc ? str_fmt("error: write %s failed", rel) : str_fmt("edited %s", rel);
}

/* R7.1: the file tools are confined to the working directory. A path escapes
 * when it is absolute or any component is ".."; anything else joins under
 * cwd. (bash is deliberately unconfined, as in every other agent.) */
static bool path_escapes(const char *rel) {
	if (rel[0] == '/') return true;
	for (const char *p = rel; *p;) {
		const char *seg = p;
		while (*p && *p != '/') p++;
		if (p - seg == 2 && seg[0] == '.' && seg[1] == '.') return true;
		while (*p == '/') p++;
	}
	return false;
}

/* Executes one tool call. Owned result string, never NULL; every failure is
 * reported in-band so the model can react to it. */
static char *tool_dispatch(const char *cwd, const char *name, const char *args_json) {
	json_error_t jerr;
	json_t *args = json_loads(args_json, 0, &jerr);
	if (!args || !json_is_object(args)) {
		if (args) json_decref(args);
		return str_fmt("bad arguments: %s", jerr.text);
	}
	const char *cmd = json_get_str(args, "cmd"), *content = json_get_str(args, "content");
	const char *path = json_get_str(args, "path") ?: "";
	const char *old = json_get_str(args, "old_string"),
		   *new_ = json_get_str(args, "new_string");
	bool file_tool = !strcmp(name, "read") || !strcmp(name, "write") || !strcmp(name, "edit");
	char *out;
	if (!strcmp(name, "bash")) out = tool_bash(cwd, cmd ? cmd : "");
	else if (file_tool && path_escapes(path))
		out = strdup("error: path escapes working directory");
	else if (!strcmp(name, "read"))
		out = (out = file_read(cwd, path, NULL))
			  ? out
			  : str_fmt("error: %s: %s", path, strerror(errno));
	else if (!strcmp(name, "write"))
		out = file_write(cwd, path, content ? content : "", content ? strlen(content) : 0)
			  ? str_fmt("error: %s: %s", path, strerror(errno))
			  : str_fmt("wrote %s", path);
	else if (!strcmp(name, "edit"))
		out = tool_edit(cwd, path, old ? old : "", new_ ? new_ : "");
	else out = str_fmt("unknown tool %s", name);
	json_decref(args);
	return out;
}

/* Tool table: name, description, then property-name/description pairs.
 * Every property is a required string — exactly bench/spec/tools.json. */
static const char *const TOOL_DEFS[][10] = {
    {"bash", "Run a shell command in the working directory.", "cmd", "the command", NULL},
    {"read", "Read a file.", "path", "relative path", NULL},
    {"write", "Write a file, replacing it entirely.", "path", "relative path", "content",
     "full contents", NULL},
    {"edit", "Replace an exact string in a file. The old string must appear exactly once.", "path",
     "relative path", "old_string", "exact text to replace", "new_string", "replacement text",
     NULL},
};

/* Owned tools array for the request body, built once. */
static json_t *tools_build(void) {
	json_t *tools = json_array();
	for (size_t i = 0; i < sizeof TOOL_DEFS / sizeof *TOOL_DEFS; i++) {
		const char *const *def = TOOL_DEFS[i];
		json_t *props = json_object(), *required = json_array();
		for (int k = 2; def[k]; k += 2) {
			json_object_set_new(
			    props, def[k],
			    json_pack("{s:s,s:s}", "type", "string", "description", def[k + 1]));
			json_array_append_new(required, json_string(def[k]));
		}
		json_array_append_new(tools, json_pack("{s:s,s:{s:s,s:s,s:{s:s,s:o,s:o}}}", "type",
						       "function", "function", "name", def[0],
						       "description", def[1], "parameters", "type",
						       "object", "properties", props, "required",
						       required));
	}
	return tools;
}

/* ---- F5: deterministic compaction (a pure function of the message list) ---- */

static bool msg_has_role(const json_t *history, size_t i, const char *role) {
	const char *v = json_get_str(json_array_get(history, i), "role");
	return v && !strcmp(v, role);
}

/* F5 budget metric (R7.2): message content plus every tool call's function
 * name and arguments — a fat write/edit payload lives in the arguments. */
static size_t history_budget_bytes(const json_t *history) {
	size_t total = 0, i, k;
	json_t *m, *call;
	json_array_foreach(history, i, m) {
		const char *c = json_get_str(m, "content");
		if (c) total += strlen(c);
		json_array_foreach(json_object_get(m, "tool_calls"), k, call) {
			const json_t *fn = json_object_get(call, "function");
			const char *name = json_get_str(fn, "name");
			const char *args = json_get_str(fn, "arguments");
			if (name) total += strlen(name);
			if (args) total += strlen(args);
		}
	}
	return total;
}

static void history_compact(json_t *history) {
	/* Step 1 (§7 ruling, extended by §10 R7.2): ALWAYS shrink every tool
	 * result — and every assistant tool-call argument — older than the last
	 * COMPACT_KEEP_LAST messages, unconditionally, even when the history is
	 * under budget. Determinism requires it. */
	for (size_t i = 0; i + COMPACT_KEEP_LAST < json_array_size(history); i++) {
		json_t *msg = json_array_get(history, i);
		const char *c = json_get_str(msg, "content");
		if (msg_has_role(history, i, "tool") && c && strlen(c) > COMPACT_TOOL_CAP) {
			char *cut = str_trunc(c, COMPACT_TOOL_CAP, "compacted");
			json_object_set_new(msg, "content", json_str_lossy(cut));
			free(cut);
		}
		size_t k;
		json_t *call;
		json_array_foreach(json_object_get(msg, "tool_calls"), k, call) {
			json_t *fn = json_object_get(call, "function");
			const char *args = json_get_str(fn, "arguments");
			if (!args || strlen(args) <= COMPACT_TOOL_CAP) continue;
			char *cut = str_trunc(args, COMPACT_TOOL_CAP, "compacted");
			json_object_set_new(fn, "arguments", json_str_lossy(cut));
			free(cut);
		}
	}
	/* Step 2: only if still over budget, drop the oldest (assistant, tool*)
	 * groups after the first user message, leaving a single marker; the
	 * system message, first user message, and last COMPACT_KEEP_LAST
	 * messages are never removed, and a group is never split. */
	if (history_budget_bytes(history) <= COMPACT_BUDGET) return;
	const char *at2 = json_get_str(json_array_get(history, 2), "content");
	bool marked = at2 && !strcmp(at2, COMPACT_MARK);
	while (history_budget_bytes(history) > COMPACT_BUDGET) {
		size_t n = json_array_size(history);
		if (n <= COMPACT_KEEP_LAST) break;
		size_t protected_from = n - COMPACT_KEEP_LAST;
		size_t lo = marked ? 3 : 2, hi = lo + 1;
		if (lo >= protected_from || !msg_has_role(history, lo, "assistant")) break;
		while (hi < protected_from && msg_has_role(history, hi, "tool")) hi++;
		if (hi < n && msg_has_role(history, hi, "tool"))
			break; /* group straddles the tail */
		for (size_t k = hi; k-- > lo;) json_array_remove(history, k);
		if (!marked) {
			json_array_insert_new(
			    history, 2,
			    json_pack("{s:s,s:s}", "role", "user", "content", COMPACT_MARK));
			marked = true;
		}
	}
}

/* ---- the loop ---- */

static void retry_backoff(int attempt) {
	sleep(attempt >= 5 ? 30 : (1u << (unsigned)attempt)); /* min(2^attempt, 30) */
}

/* Prints the [mem] line to stderr. Releases everything still held first so
 * the numbers reflect real residency, not never-freed caches. */
static void mem_report(void) {
	json_decref(g_history);
	json_decref(g_tools);
	SSL_CTX_free(g_ssl_ctx);
	OPENSSL_cleanup(); /* we exit right after; drop the library's tables too */
	malloc_trim(0);
	FILE *f = fopen("/proc/self/smaps_rollup", "r");
	long rss = 0, pss = 0;
	char line[256];
	if (f) {
		while (fgets(line, sizeof line, f)) {
			if (!strncmp(line, "Rss:", 4)) sscanf(line + 4, "%ld", &rss);
			if (!strncmp(line, "Pss:", 4)) sscanf(line + 4, "%ld", &pss);
		}
		fclose(f);
	}
	fprintf(stderr, "[mem] RSS=%.1fM PSS=%.1fM\n", (double)rss / 1024.0, (double)pss / 1024.0);
}

#ifndef TEST

int main(int argc, char **argv) {
	const char *cwd = ".", *model = DEFAULT_MODEL;
	int argi = 1;
	for (; argi < argc; argi++) {
		if (!strcmp(argv[argi], "-C") && argi + 1 < argc) cwd = argv[++argi];
		else if (!strcmp(argv[argi], "-m") && argi + 1 < argc) model = argv[++argi];
		else break;
	}
	const char *key = getenv("OPENROUTER_API_KEY");
	if (!key || !*key) {
		fprintf(stderr, "no OPENROUTER_API_KEY\n");
		return 1;
	}
	Buf prompt = {0};
	buf_append(&prompt, "", 0);
	for (; argi < argc; argi++) {
		if (prompt.len) buf_append(&prompt, " ", 1);
		buf_append(&prompt, argv[argi], strlen(argv[argi]));
	}
	signal(SIGPIPE, SIG_IGN);
	const char *url = getenv("OPENROUTER_URL");
	if (url && *url) endpoint_parse(url);
	if (g_tls) {
		g_ssl_ctx = SSL_CTX_new(TLS_client_method());
		SSL_CTX_set_default_verify_paths(g_ssl_ctx);
		SSL_CTX_set_verify(g_ssl_ctx, SSL_VERIFY_PEER, NULL);
	}

	g_history = json_array();
	json_array_append_new(g_history,
			      json_pack("{s:s,s:s}", "role", "system", "content", SYSTEM_PROMPT));
	json_t *user_msg = json_pack("{s:s}", "role", "user");
	json_object_set_new(user_msg, "content", json_str_lossy(prompt.p));
	json_array_append_new(g_history, user_msg);
	free(prompt.p);
	g_tools = tools_build();

	for (int turn = 0; turn < MAX_TURNS; turn++) {
		history_compact(g_history);
		json_t *req = json_pack("{s:s,s:O,s:O}", "model", model, "messages", g_history,
					"tools", g_tools);
		char *body = json_dumps(req, JSON_COMPACT);
		json_decref(req);

		json_t *resp = NULL;
		char lasterr[512] = "";
		for (int attempt = 0; attempt <= MAX_RETRIES; attempt++) {
			int status = 0;
			char *raw = api_post(key, body, &status);
			if (!raw) {
				snprintf(lasterr, sizeof lasterr, "network error");
				retry_backoff(attempt);
				continue;
			}
			if (status == 429 || status >= 500) {
				char *cut = str_trunc(raw, ARGS_TRACE_CAP, "truncated");
				snprintf(lasterr, sizeof lasterr, "http %d: %s", status, cut);
				free(cut);
				free(raw);
				retry_backoff(attempt);
				continue;
			}
			json_error_t jerr;
			resp = json_loads(raw, 0, &jerr);
			free(raw);
			if (!resp) {
				snprintf(lasterr, sizeof lasterr, "decode: %s", jerr.text);
				retry_backoff(attempt);
				continue;
			}
			json_t *api_err = json_object_get(resp, "error");
			if (json_is_object(api_err)) {
				int code =
				    (int)json_integer_value(json_object_get(api_err, "code"));
				const char *msg = json_get_str(api_err, "message");
				snprintf(lasterr, sizeof lasterr, "api %d: %s", code,
					 msg ? msg : "");
				json_decref(resp);
				resp = NULL;
				if (code != 429) break;
				retry_backoff(attempt);
				continue;
			}
			lasterr[0] = 0;
			break;
		}
		free(body);
		if (!resp) {
			fprintf(stderr, "failed: %s\n", lasterr);
			return 1;
		}
		json_t *choices = json_object_get(resp, "choices");
		if (json_array_size(choices) == 0) {
			fprintf(stderr, "no choices\n");
			return 1;
		}
		json_t *msg = json_object_get(json_array_get(choices, 0), "message");
		const char *content = json_get_str(msg, "content");
		json_t *calls = json_object_get(msg, "tool_calls");
		size_t ncalls = json_is_array(calls) ? json_array_size(calls) : 0;

		/* Re-echo only the fields the wire model defines, as the Go
		 * reference structs do — provider extras are dropped. */
		json_t *assistant = json_pack("{s:s}", "role", "assistant");
		if (content && *content)
			json_object_set_new(assistant, "content", json_str_lossy(content));
		json_array_append_new(g_history, assistant);
		if (ncalls == 0) {
			printf("%s\n", content ? content : "");
			json_decref(resp);
			mem_report();
			return 0;
		}
		json_t *echoed = json_array();
		json_object_set_new(assistant, "tool_calls", echoed); /* filled below, in place */
		for (size_t k = 0; k < ncalls; k++) {
			json_t *call = json_array_get(calls, k),
			       *fn = json_object_get(call, "function");
			const char *id = json_get_str(call, "id") ?: "";
			const char *name = json_get_str(fn, "name") ?: "";
			const char *args = json_get_str(fn, "arguments") ?: "";
			json_array_append_new(echoed, json_pack("{s:s,s:s,s:{s:s,s:s}}", "id", id,
								"type", "function", "function",
								"name", name, "arguments", args));
			char *out = tool_dispatch(cwd, name, args);
			char *args_cut = str_trunc(args, ARGS_TRACE_CAP, "truncated");
			fprintf(stderr, "\xc2\xb7 %s(%s) -> %zu bytes\n", name, args_cut,
				strlen(out));
			free(args_cut);
			char *result = str_trunc(out, TOOL_RESULT_CAP, "truncated");
			free(out);
			json_t *tool_msg =
			    json_pack("{s:s,s:s}", "role", "tool", "tool_call_id", id);
			json_object_set_new(tool_msg, "content", json_str_lossy(result));
			free(result);
			json_array_append_new(g_history, tool_msg);
		}
		json_decref(resp);
	}
	fprintf(stderr, "turn limit\n");
	mem_report();
	return 1;
}

#else /* ---- offline tests: gcc -DTEST; no network ---- */

static int fails;
#define CHECK(cond, what)                                                                          \
	do {                                                                                       \
		if (!(cond)) {                                                                     \
			fails++;                                                                   \
			fprintf(stderr, "FAIL: %s\n", what);                                       \
		}                                                                                  \
	} while (0)

static json_t *mkmsg(const char *role, const char *content) {
	return json_pack("{s:s,s:s}", "role", role, "content", content);
}

/* Assistant message with one write tool call carrying `args`. */
static json_t *mkcall(const char *args) {
	json_t *m = json_pack("{s:s}", "role", "assistant");
	json_object_set_new(m, "tool_calls",
			    json_pack("[{s:s,s:s,s:{s:s,s:o}}]", "id", "c", "type", "function",
				      "function", "name", "write", "arguments", json_string(args)));
	return m;
}

int main(void) {
	(void)api_post;
	(void)tools_build;
	(void)retry_backoff;
	(void)mem_report;
	(void)endpoint_parse;
	const char *d = "/tmp/minagent-c-test";

	/* F6: edit tool */
	CHECK(!system("mkdir -p /tmp/minagent-c-test && printf 'aaa bbb ccc bbb\\n' > "
		      "/tmp/minagent-c-test/f.txt"),
	      "setup");
	char *r = tool_dispatch(
	    d, "edit", "{\"path\":\"f.txt\",\"old_string\":\"ccc\",\"new_string\":\"XX\"}");
	CHECK(!strcmp(r, "edited f.txt"), "edit: unique match");
	free(r);
	char *f = file_read(d, "f.txt", NULL);
	CHECK(f && !strcmp(f, "aaa bbb XX bbb\n"), "edit: file content after edit");
	free(f);
	r = tool_dispatch(d, "edit",
			  "{\"path\":\"f.txt\",\"old_string\":\"zzz\",\"new_string\":\"y\"}");
	CHECK(!strcmp(r, "error: old_string not found"), "edit: not found");
	free(r);
	r = tool_dispatch(d, "edit",
			  "{\"path\":\"f.txt\",\"old_string\":\"bbb\",\"new_string\":\"y\"}");
	CHECK(!strcmp(r, "error: old_string is not unique (2 matches)"), "edit: not unique");
	free(r);
	r = tool_dispatch(d, "edit",
			  "{\"path\":\"nope.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}");
	CHECK(!strncmp(r, "error: ", 7), "edit: missing file");
	free(r);

	/* R7.1: file tools stay confined to the -C directory */
	unlink("/tmp/escape.txt");
	r = tool_dispatch(d, "write", "{\"path\":\"../escape.txt\",\"content\":\"x\"}");
	CHECK(!strcmp(r, "error: path escapes working directory"), "confine: ../ write rejected");
	free(r);
	CHECK(access("/tmp/escape.txt", F_OK) != 0, "confine: nothing written outside workdir");
	r = tool_dispatch(d, "read", "{\"path\":\"/etc/passwd\"}");
	CHECK(!strcmp(r, "error: path escapes working directory"),
	      "confine: absolute read rejected");
	free(r);
	r = tool_dispatch(d, "edit",
			  "{\"path\":\"a/../f.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}");
	CHECK(!strcmp(r, "error: path escapes working directory"), "confine: inner .. rejected");
	free(r);
	r = tool_dispatch(d, "read", "{\"path\":\"./f.txt\"}");
	CHECK(r && !strncmp(r, "aaa", 3), "confine: legit relative path still works");
	free(r);

	/* F5 case 0 (§7): step 1 is unconditional — old tool results shrink
	 * even when the whole history is far under budget */
	char kb[1001];
	memset(kb, 'y', 1000);
	kb[1000] = 0;
	json_t *ms0 = json_array();
	json_array_append_new(ms0, mkmsg("system", "sys"));
	json_array_append_new(ms0, mkmsg("user", "first task"));
	for (int i = 0; i < 5; i++) { /* 12 msgs total, ~5KB << budget */
		json_array_append_new(ms0, mkmsg("assistant", "calling tool"));
		json_array_append_new(ms0, mkmsg("tool", kb));
	}
	history_compact(ms0);
	const char *c0 = json_get_str(json_array_get(ms0, 3), "content");
	CHECK(c0 && strlen(c0) == 514 && strstr(c0, "...[compacted]"),
	      "0: old tool shrunk under budget");
	c0 = json_get_str(json_array_get(ms0, 5), "content");
	CHECK(c0 && strlen(c0) == 514, "0: last pre-window tool shrunk too");
	c0 = json_get_str(json_array_get(ms0, 7), "content");
	CHECK(c0 && strlen(c0) == 1000, "0: tool inside last 6 untouched");
	CHECK(json_array_size(ms0) == 12 && !msg_has_role(ms0, 2, "user"),
	      "0: nothing removed, no marker");
	json_decref(ms0);

	/* F5 case A: step 1 alone suffices (20 groups x 10KB -> old tools shrink) */
	char big[10001];
	memset(big, 'x', 10000);
	big[10000] = 0;
	json_t *ms = json_array();
	json_array_append_new(ms, mkmsg("system", "sys"));
	json_array_append_new(ms, mkmsg("user", "first task"));
	for (int i = 0; i < 20; i++) {
		json_array_append_new(ms, mkmsg("assistant", "calling tool"));
		json_array_append_new(ms, mkmsg("tool", big));
	}
	size_t n0 = json_array_size(ms);
	history_compact(ms);
	CHECK(history_budget_bytes(ms) <= COMPACT_BUDGET, "A: budget respected");
	CHECK(json_array_size(ms) == n0, "A: no messages removed");
	const char *c = json_get_str(json_array_get(ms, 3), "content");
	CHECK(c && strlen(c) == 514 && strstr(c, "...[compacted]"), "A: old tool truncated");
	c = json_get_str(json_array_get(ms, n0 - 1), "content");
	CHECK(c && strlen(c) == 10000, "A: recent tool untouched");
	json_decref(ms);

	/* F5 case B: step 2 needed (300 groups x 5KB -> still over after step 1) */
	big[5000] = 0;
	ms = json_array();
	json_array_append_new(ms, mkmsg("system", "sys"));
	json_array_append_new(ms, mkmsg("user", "first task"));
	for (int i = 0; i < 300; i++) {
		json_array_append_new(ms, mkmsg("assistant", "calling tool"));
		json_array_append_new(ms, mkmsg("tool", big));
	}
	size_t N = json_array_size(ms);
	char *last6[6];
	for (int i = 0; i < 6; i++)
		last6[i] = json_dumps(json_array_get(ms, N - 6 + (size_t)i),
				      JSON_COMPACT | JSON_SORT_KEYS);
	history_compact(ms);
	CHECK(history_budget_bytes(ms) <= COMPACT_BUDGET, "B: budget respected");
	CHECK(msg_has_role(ms, 0, "system"), "B: system kept");
	c = json_get_str(json_array_get(ms, 1), "content");
	CHECK(msg_has_role(ms, 1, "user") && c && !strcmp(c, "first task"), "B: first user kept");
	c = json_get_str(json_array_get(ms, 2), "content");
	CHECK(msg_has_role(ms, 2, "user") && c && !strcmp(c, COMPACT_MARK), "B: marker at index 2");
	CHECK(msg_has_role(ms, 3, "assistant"), "B: groups still start with assistant");
	size_t M = json_array_size(ms);
	CHECK(M < N, "B: messages removed");
	for (int i = 0; i < 6; i++) { /* last 6 byte-identical, in order */
		char *now = json_dumps(json_array_get(ms, M - 6 + (size_t)i),
				       JSON_COMPACT | JSON_SORT_KEYS);
		CHECK(!strcmp(now, last6[i]), "B: last-6 message intact");
		free(now);
	}
	int markers = 0;
	for (size_t i = 0; i < M; i++) {
		c = json_get_str(json_array_get(ms, i), "content");
		if (c && !strcmp(c, COMPACT_MARK)) markers++;
	}
	CHECK(markers == 1, "B: exactly one marker");

	/* F5 case C: recompaction reuses the marker instead of adding another */
	for (int i = 0; i < 300; i++) {
		json_array_append_new(ms, mkmsg("assistant", "calling tool"));
		json_array_append_new(ms, mkmsg("tool", big));
	}
	history_compact(ms);
	CHECK(history_budget_bytes(ms) <= COMPACT_BUDGET, "C: budget respected");
	markers = 0;
	M = json_array_size(ms);
	for (size_t i = 0; i < M; i++) {
		c = json_get_str(json_array_get(ms, i), "content");
		if (c && !strcmp(c, COMPACT_MARK)) markers++;
	}
	CHECK(markers == 1, "C: marker not duplicated");
	json_decref(ms);
	for (int i = 0; i < 6; i++) free(last6[i]);

	/* F5 case D (§10 R7.2): tool-call arguments count toward the budget and
	 * age-truncate like tool results once older than the last 6 */
	char *fat = malloc(40001);
	memset(fat, 'z', 40000);
	fat[40000] = 0;
	json_t *msd = json_array();
	json_array_append_new(msd, mkmsg("system", "sys"));
	json_array_append_new(msd, mkmsg("user", "first task"));
	json_array_append_new(msd, mkcall(fat)); /* index 2: will age out */
	json_array_append_new(msd, mkmsg("tool", "wrote x"));
	for (int i = 0; i < 4; i++) {
		json_array_append_new(msd, mkmsg("assistant", "calling tool"));
		json_array_append_new(msd, mkmsg("tool", "ok"));
	}
	json_array_append_new(msd, mkcall(fat)); /* index 12: inside last 6 */
	json_array_append_new(msd, mkmsg("tool", "wrote y"));
	size_t before = history_budget_bytes(msd);
	CHECK(before > 80000, "D: arguments counted in budget");
	history_compact(msd);
	const json_t *fn = json_object_get(
	    json_array_get(json_object_get(json_array_get(msd, 2), "tool_calls"), 0), "function");
	c = json_get_str(fn, "arguments");
	CHECK(c && strlen(c) == 514 && strstr(c, "...[compacted]"),
	      "D: old fat argument truncated");
	fn = json_object_get(
	    json_array_get(json_object_get(json_array_get(msd, 12), "tool_calls"), 0), "function");
	c = json_get_str(fn, "arguments");
	CHECK(c && strlen(c) == 40000, "D: recent fat argument untouched");
	CHECK(history_budget_bytes(msd) < before, "D: budget shrank");
	CHECK(json_array_size(msd) == 14 && !msg_has_role(msd, 2, "user"),
	      "D: nothing removed, no marker");
	json_decref(msd);
	free(fat);

	printf(fails ? "FAIL (%d)\n" : "PASS (all offline tests)\n", fails);
	return fails != 0;
}
#endif
