// minagent-c: an agent is HTTP + tool calling + JSON. This is that claim, in C.
// v2: adds edit tool (F6) and deterministic context compaction (F5) per UPGRADE.md.
#define _GNU_SOURCE
#include <errno.h>
#include <malloc.h>
#include <netdb.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <openssl/ssl.h>
#include <jansson.h>

#define HOST "openrouter.ai"
#define URLPATH "/api/v1/chat/completions"
#define SYSPROMPT "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."
#define BUDGET 120000
#define MARK "[compacted: earlier turns removed]"

static SSL_CTX *g_ctx;
static json_t *g_msgs, *g_tools; // freed in report() so [mem] shows real residency

// endpoint, overridable via OPENROUTER_URL (conformance hook, UPGRADE.md §6)
static char g_host[256] = HOST, g_port[16] = "443", g_hosthdr[280] = HOST;
static const char *g_path = URLPATH;
static int g_tls = 1;

static void set_url(const char *u) { // u must outlive us (it's the env string)
	if (!strncmp(u, "http://", 7)) { g_tls = 0; u += 7; strcpy(g_port, "80"); }
	else if (!strncmp(u, "https://", 8)) { g_tls = 1; u += 8; strcpy(g_port, "443"); }
	const char *sl = strchrnul(u, '/');
	g_path = *sl ? sl : "/";
	snprintf(g_hosthdr, sizeof g_hosthdr, "%.*s", (int)(sl - u), u);
	char *col = strchr(g_hosthdr, ':');
	if (col) snprintf(g_port, sizeof g_port, "%s", col + 1);
	snprintf(g_host, sizeof g_host, "%.*s",
	         col ? (int)(col - g_hosthdr) : (int)strlen(g_hosthdr), g_hosthdr);
}

// ---- small helpers ----

typedef struct { char *p; size_t len, cap; } Buf; // growable, always NUL-terminated

static void bput(Buf *b, const void *d, size_t n) {
	if (b->len + n + 1 > b->cap) {
		b->cap = b->cap ? b->cap : 8192;
		while (b->cap < b->len + n + 1) b->cap *= 2;
		b->p = realloc(b->p, b->cap);
	}
	memcpy(b->p + b->len, d, n);
	b->p[b->len += n] = 0;
}

static char *afmt(const char *fmt, ...) { // malloc'd sprintf
	va_list ap;
	char *s = NULL;
	va_start(ap, fmt);
	if (vasprintf(&s, fmt, ap) < 0) s = strdup("error");
	va_end(ap);
	return s;
}

static char *truncs(const char *s, size_t n, const char *tag) { // cap at n bytes + "...[tag]"
	if (strlen(s) <= n) return strdup(s);
	while (n && ((unsigned char)s[n] & 0xC0) == 0x80) n--; // don't split UTF-8
	return afmt("%.*s...[%s]", (int)n, s, tag);
}

static json_t *jstr(const char *s) { // json_string that survives non-UTF-8 bytes
	json_t *j = json_string(s);
	if (j) return j;
	char *c = strdup(s);
	for (char *p = c; *p; p++)
		if ((unsigned char)*p >= 0x80) *p = '?';
	j = json_string(c);
	free(c);
	return j;
}

static const char *jsv(json_t *o, const char *k) { // string field, or NULL
	return json_string_value(json_object_get(o, k));
}

// ---- HTTP/1.1 over TLS, by hand ----

static void dechunk(const char *p, size_t len, Buf *out) {
	const char *end = p + len;
	while (p < end) {
		unsigned long n = strtoul(p, NULL, 16); // buffer is NUL-terminated overall
		const char *nl = memmem(p, (size_t)(end - p), "\r\n", 2);
		if (!nl || n == 0) return;
		p = nl + 2;
		if ((size_t)(end - p) < n) n = (unsigned long)(end - p);
		bput(out, p, n);
		p += n + 2; // chunk data + trailing CRLF
	}
}

static int net_talk(const char *req, size_t reqlen, Buf *out) {
	struct addrinfo hints = {0}, *res = NULL, *ai;
	hints.ai_socktype = SOCK_STREAM;
	int fd = -1, rc = -1;
	if (getaddrinfo(g_host, g_port, &hints, &res)) return -1;
	for (ai = res; ai && fd < 0; ai = ai->ai_next) {
		fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
		if (fd < 0) continue;
		struct timeval tv = {180, 0};
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
		if (connect(fd, ai->ai_addr, ai->ai_addrlen)) { close(fd); fd = -1; }
	}
	freeaddrinfo(res);
	if (fd < 0) return -1;
	char tmp[16384];
	if (!g_tls) { // plain HTTP: only for the OPENROUTER_URL mock hook
		size_t off = 0;
		ssize_t n = 1;
		while (off < reqlen && (n = write(fd, req + off, reqlen - off)) > 0) off += (size_t)n;
		while (n > 0 && (n = read(fd, tmp, sizeof tmp)) > 0) bput(out, tmp, (size_t)n);
		if (n == 0) rc = 0;
		close(fd);
		return rc;
	}
	SSL *ssl = SSL_new(g_ctx);
	SSL_set_tlsext_host_name(ssl, g_host);
	SSL_set1_host(ssl, g_host);
	SSL_set_fd(ssl, fd);
	if (SSL_connect(ssl) == 1) {
		size_t off = 0;
		int n = 1;
		while (off < reqlen && (n = SSL_write(ssl, req + off, (int)(reqlen - off))) > 0)
			off += (size_t)n;
		while (n > 0 && (n = SSL_read(ssl, tmp, sizeof tmp)) > 0)
			bput(out, tmp, (size_t)n);
		int e = SSL_get_error(ssl, n);
		// clean close, or unclean EOF after data: accept; a truncated body
		// fails JSON decode and is retried upstream
		if (e == SSL_ERROR_ZERO_RETURN || (e == SSL_ERROR_SYSCALL && out->len > 0)) rc = 0;
	}
	SSL_free(ssl);
	close(fd);
	return rc;
}

// POST body to the API; malloc'd (de-chunked) response body, or NULL on
// network/TLS error, with the HTTP status in *status.
static char *http_post(const char *key, const char *body, int *status) {
	Buf req = {0}, raw = {0};
	char *hdr = afmt("POST %s HTTP/1.1\r\nHost: %s\r\n"
	                 "Authorization: Bearer %s\r\nContent-Type: application/json\r\n"
	                 "Content-Length: %zu\r\nConnection: close\r\n\r\n",
	                 g_path, g_hosthdr, key, strlen(body));
	bput(&req, hdr, strlen(hdr));
	bput(&req, body, strlen(body));
	free(hdr);
	int rc = net_talk(req.p, req.len, &raw);
	free(req.p);
	if (rc != 0 || raw.len == 0) { free(raw.p); return NULL; }
	char *hend = memmem(raw.p, raw.len, "\r\n\r\n", 4);
	if (!hend || sscanf(raw.p, "HTTP/%*s %d", status) != 1) { free(raw.p); return NULL; }
	char *bstart = hend + 4;
	size_t blen = raw.len - (size_t)(bstart - raw.p);
	*hend = 0; // headers are now a C string
	Buf out = {0};
	if (strcasestr(raw.p, "transfer-encoding:") && strcasestr(raw.p, "chunked"))
		dechunk(bstart, blen, &out);
	else
		bput(&out, bstart, blen);
	if (!out.p) bput(&out, "", 0);
	free(raw.p);
	return out.p;
}

// ---- tools ----

static char *run_bash(const char *cwd, const char *cmd) {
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
	while ((n = read(fds[0], tmp, sizeof tmp)) > 0) bput(&b, tmp, (size_t)n);
	close(fds[0]);
	int st = 0;
	waitpid(pid, &st, 0);
	if (!b.p) bput(&b, "", 0);
	if (!st) return b.p;
	char *r = WIFEXITED(st) ? afmt("exit error: exit status %d\n%s", WEXITSTATUS(st), b.p)
	                        : afmt("exit error: signal %d\n%s", st & 0x7f, b.p);
	free(b.p);
	return r;
}

static char *slurp(const char *cwd, const char *rel, size_t *len) { // NULL on error (errno set)
	char *p = afmt("%s/%s", cwd, rel);
	FILE *f = fopen(p, "rb");
	free(p);
	if (!f) return NULL;
	Buf b = {0};
	char tmp[8192];
	size_t n;
	bput(&b, "", 0);
	while ((n = fread(tmp, 1, sizeof tmp, f)) > 0) bput(&b, tmp, n);
	fclose(f);
	if (len) *len = b.len;
	return b.p;
}

static int spew(const char *cwd, const char *rel, const char *d, size_t n) {
	char *p = afmt("%s/%s", cwd, rel);
	FILE *f = fopen(p, "wb");
	free(p);
	if (!f) return -1;
	size_t w = fwrite(d, 1, n, f);
	return (fclose(f) || w != n) ? -1 : 0;
}

static char *do_edit(const char *cwd, const char *rel, const char *old, const char *new_) {
	size_t flen, ol = strlen(old);
	char *f = slurp(cwd, rel, &flen);
	if (!f) return afmt("error: %s: %s", rel, strerror(errno));
	int cnt = 0;
	char *hit = NULL;
	if (ol)
		for (char *q = f; (q = strstr(q, old)); q += ol)
			if (!cnt++) hit = q;
	if (cnt != 1) {
		free(f);
		return cnt ? afmt("error: old_string is not unique (%d matches)", cnt)
		           : strdup("error: old_string not found");
	}
	Buf b = {0};
	bput(&b, f, (size_t)(hit - f));
	bput(&b, new_, strlen(new_));
	bput(&b, hit + ol, flen - (size_t)(hit - f) - ol);
	free(f);
	int rc = spew(cwd, rel, b.p, b.len);
	free(b.p);
	return rc ? afmt("error: write %s failed", rel) : afmt("edited %s", rel);
}

static char *dispatch(const char *cwd, const char *name, const char *args_json) {
	json_error_t jerr;
	json_t *a = json_loads(args_json, 0, &jerr);
	if (!a || !json_is_object(a)) {
		if (a) json_decref(a);
		return afmt("bad arguments: %s", jerr.text);
	}
	const char *cmd = jsv(a, "cmd"), *content = jsv(a, "content");
	const char *path = jsv(a, "path") ?: "", *old = jsv(a, "old_string"), *new_ = jsv(a, "new_string");
	char *out;
	if (!strcmp(name, "bash")) out = run_bash(cwd, cmd ? cmd : "");
	else if (!strcmp(name, "read"))
		out = (out = slurp(cwd, path, NULL)) ? out : afmt("error: %s: %s", path, strerror(errno));
	else if (!strcmp(name, "write"))
		out = spew(cwd, path, content ? content : "", content ? strlen(content) : 0)
		          ? afmt("error: %s: %s", path, strerror(errno)) : afmt("wrote %s", path);
	else if (!strcmp(name, "edit")) out = do_edit(cwd, path, old ? old : "", new_ ? new_ : "");
	else out = afmt("unknown tool %s", name);
	json_decref(a);
	return out;
}

// name, description, then prop-name/prop-description pairs (all required)
static const char *TOOLS[][10] = {
	{"bash", "Run a shell command in the working directory.", "cmd", "the command", 0},
	{"read", "Read a file.", "path", "relative path", 0},
	{"write", "Write a file, replacing it entirely.",
	 "path", "relative path", "content", "full contents", 0},
	{"edit", "Replace an exact string in a file. The old string must appear exactly once.",
	 "path", "relative path", "old_string", "exact text to replace",
	 "new_string", "replacement text", 0},
};

static json_t *build_tools(void) {
	json_t *ts = json_array();
	for (size_t i = 0; i < sizeof TOOLS / sizeof *TOOLS; i++) {
		json_t *props = json_object(), *req = json_array();
		for (int k = 2; TOOLS[i][k]; k += 2) {
			json_object_set_new(props, TOOLS[i][k],
				json_pack("{s:s,s:s}", "type", "string", "description", TOOLS[i][k + 1]));
			json_array_append_new(req, json_string(TOOLS[i][k]));
		}
		json_array_append_new(ts, json_pack("{s:s,s:{s:s,s:s,s:{s:s,s:o,s:o}}}",
			"type", "function", "function", "name", TOOLS[i][0], "description", TOOLS[i][1],
			"parameters", "type", "object", "properties", props, "required", req));
	}
	return ts;
}

// ---- F5: deterministic compaction (pure function of the message list) ----

static int isrole(json_t *ms, size_t i, const char *r) {
	const char *v = jsv(json_array_get(ms, i), "role");
	return v && !strcmp(v, r);
}

static size_t content_bytes(json_t *ms) {
	size_t t = 0, i;
	json_t *m;
	json_array_foreach(ms, i, m) {
		const char *c = jsv(m, "content");
		if (c) t += strlen(c);
	}
	return t;
}

static void compact(json_t *ms) {
	// step 1 (§7): ALWAYS shrink every tool result older than the last 6
	// messages — unconditional, even when the history is under budget
	for (size_t i = 0; i + 6 < json_array_size(ms); i++) {
		if (!isrole(ms, i, "tool")) continue;
		const char *c = jsv(json_array_get(ms, i), "content");
		if (!c || strlen(c) <= 500) continue;
		char *t = truncs(c, 500, "compacted");
		json_object_set_new(json_array_get(ms, i), "content", jstr(t));
		free(t);
	}
	// step 2: only if still over budget, drop oldest (assistant, tool*) groups
	// after the first user message, leaving one marker; never touch system,
	// first user, or the last 6
	if (content_bytes(ms) <= BUDGET) return;
	const char *c2 = jsv(json_array_get(ms, 2), "content");
	int marked = c2 && !strcmp(c2, MARK);
	while (content_bytes(ms) > BUDGET) {
		size_t n = json_array_size(ms);
		if (n <= 6) break;
		size_t keep = n - 6, lo = 2 + (size_t)marked, hi = lo + 1;
		if (lo >= keep || !isrole(ms, lo, "assistant")) break;
		while (hi < keep && isrole(ms, hi, "tool")) hi++;
		if (hi < n && isrole(ms, hi, "tool")) break; // group straddles the protected tail
		for (size_t k = hi; k-- > lo;) json_array_remove(ms, k);
		if (!marked) {
			json_array_insert_new(ms, 2, json_pack("{s:s,s:s}", "role", "user", "content", MARK));
			marked = 1;
		}
	}
}

// ---- the loop ----

static void backoff(int attempt) {
	sleep(attempt >= 5 ? 30 : (1u << attempt)); // min(2^attempt, 30)
}

static void report(void) {
	json_decref(g_msgs);      // release what we can so [mem] shows real residency
	json_decref(g_tools);
	SSL_CTX_free(g_ctx);
	OPENSSL_cleanup();        // we exit right after; drop the library's tables too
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
	fprintf(stderr, "[mem] RSS=%.1fM PSS=%.1fM\n", rss / 1024.0, pss / 1024.0);
}

#ifndef TEST
int main(int argc, char **argv) {
	const char *cwd = ".", *model = "stealth/ox-alpha";
	int i = 1;
	for (; i < argc; i++) {
		if (!strcmp(argv[i], "-C") && i + 1 < argc) cwd = argv[++i];
		else if (!strcmp(argv[i], "-m") && i + 1 < argc) model = argv[++i];
		else break;
	}
	const char *key = getenv("OPENROUTER_API_KEY");
	if (!key || !*key) { fprintf(stderr, "no OPENROUTER_API_KEY\n"); return 1; }
	Buf prompt = {0};
	bput(&prompt, "", 0);
	for (; i < argc; i++) {
		if (prompt.len) bput(&prompt, " ", 1);
		bput(&prompt, argv[i], strlen(argv[i]));
	}
	signal(SIGPIPE, SIG_IGN);
	const char *url = getenv("OPENROUTER_URL");
	if (url && *url) set_url(url);
	if (g_tls) {
		g_ctx = SSL_CTX_new(TLS_client_method());
		SSL_CTX_set_default_verify_paths(g_ctx);
		SSL_CTX_set_verify(g_ctx, SSL_VERIFY_PEER, NULL);
	}

	g_msgs = json_array();
	json_array_append_new(g_msgs, json_pack("{s:s,s:s}", "role", "system", "content", SYSPROMPT));
	json_t *um = json_pack("{s:s}", "role", "user");
	json_object_set_new(um, "content", jstr(prompt.p));
	json_array_append_new(g_msgs, um);
	free(prompt.p);
	g_tools = build_tools();

	for (int turn = 0; turn < 20; turn++) {
		compact(g_msgs);
		json_t *reqj = json_pack("{s:s,s:O,s:O}", "model", model, "messages", g_msgs, "tools", g_tools);
		char *body = json_dumps(reqj, JSON_COMPACT);
		json_decref(reqj);
		json_t *resp = NULL;
		char lasterr[512] = "";
		for (int attempt = 0; attempt <= 8; attempt++) {
			int status = 0;
			char *raw = http_post(key, body, &status);
			if (!raw) {
				snprintf(lasterr, sizeof lasterr, "network error");
				backoff(attempt);
				continue;
			}
			if (status == 429 || status >= 500) {
				char *t = truncs(raw, 120, "truncated");
				snprintf(lasterr, sizeof lasterr, "http %d: %s", status, t);
				free(t);
				free(raw);
				backoff(attempt);
				continue;
			}
			json_error_t jerr;
			resp = json_loads(raw, 0, &jerr);
			free(raw);
			if (!resp) {
				snprintf(lasterr, sizeof lasterr, "decode: %s", jerr.text);
				backoff(attempt);
				continue;
			}
			json_t *err = json_object_get(resp, "error");
			if (json_is_object(err)) {
				int code = (int)json_integer_value(json_object_get(err, "code"));
				const char *em = json_string_value(json_object_get(err, "message"));
				snprintf(lasterr, sizeof lasterr, "api %d: %s", code, em ? em : "");
				json_decref(resp);
				resp = NULL;
				if (code != 429) break;
				backoff(attempt);
				continue;
			}
			lasterr[0] = 0;
			break;
		}
		free(body);
		if (!resp) { fprintf(stderr, "failed: %s\n", lasterr); return 1; }
		json_t *choices = json_object_get(resp, "choices");
		if (json_array_size(choices) == 0) { fprintf(stderr, "no choices\n"); return 1; }
		json_t *m = json_object_get(json_array_get(choices, 0), "message");
		const char *content = jsv(m, "content");
		json_t *tcs = json_object_get(m, "tool_calls");
		size_t ntc = json_is_array(tcs) ? json_array_size(tcs) : 0;

		// re-echo only the fields the wire model defines (as the Go structs do)
		json_t *am = json_pack("{s:s}", "role", "assistant");
		if (content && *content) json_object_set_new(am, "content", jstr(content));
		json_array_append_new(g_msgs, am);
		if (ntc == 0) {
			printf("%s\n", content ? content : "");
			json_decref(resp);
			report();
			return 0;
		}
		json_t *clean = json_array();
		json_object_set_new(am, "tool_calls", clean); // filled below, in place
		for (size_t k = 0; k < ntc; k++) {
			json_t *tc = json_array_get(tcs, k), *fn = json_object_get(tc, "function");
			const char *id = jsv(tc, "id") ?: "";
			const char *nm = jsv(fn, "name") ?: "";
			const char *ar = jsv(fn, "arguments") ?: "";
			json_array_append_new(clean, json_pack("{s:s,s:s,s:{s:s,s:s}}",
				"id", id, "type", "function", "function", "name", nm, "arguments", ar));
			char *out = dispatch(cwd, nm, ar);
			char *ashort = truncs(ar, 120, "truncated");
			fprintf(stderr, "\xc2\xb7 %s(%s) -> %zu bytes\n", nm, ashort, strlen(out));
			free(ashort);
			char *tout = truncs(out, 30000, "truncated");
			free(out);
			json_t *tm = json_pack("{s:s,s:s}", "role", "tool", "tool_call_id", id);
			json_object_set_new(tm, "content", jstr(tout));
			free(tout);
			json_array_append_new(g_msgs, tm);
		}
		json_decref(resp);
	}
	fprintf(stderr, "turn limit\n");
	report();
	return 1;
}

#else // ---- offline tests: gcc -DTEST; no network ----

static int fails;
#define CHECK(cond, what) do { if (!(cond)) { fails++; fprintf(stderr, "FAIL: %s\n", what); } } while (0)

static json_t *mkmsg(const char *role, const char *content) {
	return json_pack("{s:s,s:s}", "role", role, "content", content);
}

int main(void) {
	(void)http_post; (void)build_tools; (void)backoff; (void)report; (void)set_url;
	const char *d = "/tmp/minagent-c-test";
	// F6: edit tool
	CHECK(!system("mkdir -p /tmp/minagent-c-test && printf 'aaa bbb ccc bbb\\n' > /tmp/minagent-c-test/f.txt"), "setup");
	char *r = dispatch(d, "edit", "{\"path\":\"f.txt\",\"old_string\":\"ccc\",\"new_string\":\"XX\"}");
	CHECK(!strcmp(r, "edited f.txt"), "edit: unique match");
	free(r);
	char *f = slurp(d, "f.txt", NULL);
	CHECK(f && !strcmp(f, "aaa bbb XX bbb\n"), "edit: file content after edit");
	free(f);
	r = dispatch(d, "edit", "{\"path\":\"f.txt\",\"old_string\":\"zzz\",\"new_string\":\"y\"}");
	CHECK(!strcmp(r, "error: old_string not found"), "edit: not found");
	free(r);
	r = dispatch(d, "edit", "{\"path\":\"f.txt\",\"old_string\":\"bbb\",\"new_string\":\"y\"}");
	CHECK(!strcmp(r, "error: old_string is not unique (2 matches)"), "edit: not unique");
	free(r);
	r = dispatch(d, "edit", "{\"path\":\"nope.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}");
	CHECK(!strncmp(r, "error: ", 7), "edit: missing file");
	free(r);

	// F5 case 0 (§7): step 1 is unconditional — old tool results shrink even
	// when the whole history is far under budget
	char kb[1001];
	memset(kb, 'y', 1000);
	kb[1000] = 0;
	json_t *ms0 = json_array();
	json_array_append_new(ms0, mkmsg("system", "sys"));
	json_array_append_new(ms0, mkmsg("user", "first task"));
	for (int i = 0; i < 5; i++) { // 10 msgs total, ~5KB << BUDGET
		json_array_append_new(ms0, mkmsg("assistant", "calling tool"));
		json_array_append_new(ms0, mkmsg("tool", kb));
	}
	compact(ms0);
	const char *c0 = jsv(json_array_get(ms0, 3), "content");
	CHECK(c0 && strlen(c0) == 514 && strstr(c0, "...[compacted]"), "0: old tool shrunk under budget");
	c0 = jsv(json_array_get(ms0, 5), "content");
	CHECK(c0 && strlen(c0) == 514, "0: last pre-window tool shrunk too");
	c0 = jsv(json_array_get(ms0, 7), "content");
	CHECK(c0 && strlen(c0) == 1000, "0: tool inside last 6 untouched");
	CHECK(json_array_size(ms0) == 12 && !isrole(ms0, 2, "user"), "0: nothing removed, no marker");
	json_decref(ms0);

	// F5 case A: step 1 alone suffices (20 groups x 10KB -> old tools shrink)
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
	compact(ms);
	CHECK(content_bytes(ms) <= BUDGET, "A: budget respected");
	CHECK(json_array_size(ms) == n0, "A: no messages removed");
	const char *c = jsv(json_array_get(ms, 3), "content");
	CHECK(c && strlen(c) == 514 && strstr(c, "...[compacted]"), "A: old tool truncated");
	c = jsv(json_array_get(ms, n0 - 1), "content");
	CHECK(c && strlen(c) == 10000, "A: recent tool untouched");
	json_decref(ms);

	// F5 case B: step 2 needed (300 groups x 5KB -> still over after step 1)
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
		last6[i] = json_dumps(json_array_get(ms, N - 6 + i), JSON_COMPACT | JSON_SORT_KEYS);
	compact(ms);
	CHECK(content_bytes(ms) <= BUDGET, "B: budget respected");
	CHECK(isrole(ms, 0, "system"), "B: system kept");
	c = jsv(json_array_get(ms, 1), "content");
	CHECK(isrole(ms, 1, "user") && c && !strcmp(c, "first task"), "B: first user kept");
	c = jsv(json_array_get(ms, 2), "content");
	CHECK(isrole(ms, 2, "user") && c && !strcmp(c, MARK), "B: marker at index 2");
	CHECK(isrole(ms, 3, "assistant"), "B: groups still start with assistant");
	size_t M = json_array_size(ms);
	CHECK(M < N, "B: messages removed");
	for (int i = 0; i < 6; i++) { // last 6 byte-identical, in order
		char *now = json_dumps(json_array_get(ms, M - 6 + i), JSON_COMPACT | JSON_SORT_KEYS);
		CHECK(!strcmp(now, last6[i]), "B: last-6 message intact");
		free(now);
	}
	int markers = 0;
	for (size_t i = 0; i < M; i++) {
		c = jsv(json_array_get(ms, i), "content");
		if (c && !strcmp(c, MARK)) markers++;
	}
	CHECK(markers == 1, "B: exactly one marker");

	// F5 case C: recompaction reuses the marker instead of adding another
	for (int i = 0; i < 300; i++) {
		json_array_append_new(ms, mkmsg("assistant", "calling tool"));
		json_array_append_new(ms, mkmsg("tool", big));
	}
	compact(ms);
	CHECK(content_bytes(ms) <= BUDGET, "C: budget respected");
	markers = 0;
	M = json_array_size(ms);
	for (size_t i = 0; i < M; i++) {
		c = jsv(json_array_get(ms, i), "content");
		if (c && !strcmp(c, MARK)) markers++;
	}
	CHECK(markers == 1, "C: marker not duplicated");
	json_decref(ms);
	for (int i = 0; i < 6; i++) free(last6[i]);

	printf(fails ? "FAIL (%d)\n" : "PASS (all offline tests)\n", fails);
	return fails != 0;
}
#endif
