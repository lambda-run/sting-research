/* minagent-c: a compact OpenAI-compatible coding agent.
 *
 * Requests go over one reusable HTTP/2 connection (with --stream the response
 * arrives as SSE, otherwise as one JSON body). Servers without HTTP/2 fall
 * back to HTTP/1.1, and a broken H2 stream is retried on a fresh HTTP/1.1
 * connection. Each fleet worker owns its connection.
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
#include <fcntl.h>
#include <jansson.h>
#include <netdb.h>
#include <nghttp2/nghttp2.h>
#include <openssl/ssl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_HOST "api.b.ai"
#define DEFAULT_PATH "/v1/chat/completions"
#define SYSTEM_PROMPT                                                                              \
	"You are a coding agent. Use the tools to inspect and edit files in the working "          \
	"directory. When the task is done, reply with a short summary and no tool call."
#define DEFAULT_MODEL      "glm-5.3-flash"
#define MAX_TURNS          20
#define MAX_RETRIES        8
#define TOOL_RESULT_CAP    30000  /* bytes of tool output sent back to the model */
#define ARGS_TRACE_CAP     120    /* bytes of tool arguments echoed to stderr */
#define COMPACT_BUDGET     120000 /* compact history above this approximate byte count */
#define COMPACT_TOOL_CAP   500    /* retained bytes from old tool results */
#define COMPACT_KEEP_LAST  6      /* recent messages that compaction never touches */
#define COMPACT_MARK       "[compacted: earlier turns removed]"
#define IO_TIMEOUT_SECONDS 180  /* socket stall: no bytes at all for this long */
#define SSE_IDLE_SECONDS   30   /* stream stall: no state-advancing event for this long */
#define SSE_MAX_CALLS      4096 /* tool_calls "index" values beyond this are rejected */

/* Parsed endpoint. The path points into the process environment and therefore
 * remains valid for the lifetime of the agent. */
static char g_host[256] = DEFAULT_HOST; /* name for DNS and SNI */
static char g_port[16] = "443";
static char g_hosthdr[280] = DEFAULT_HOST; /* authority as given, for the Host header */
static const char *g_path = DEFAULT_PATH;
static bool g_tls = true;
static bool g_http_trace;

static SSL_CTX *g_ssl_ctx; /* owned by main; shared read-only by fleet threads */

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

/* ---- arena: per-agent bump allocator over mmap'd blocks ----
 *
 * alloc = bump a cursor; there is no per-object free. arena_reset drops
 * everything at once (a whole turn's scratch, or a whole agent's history).
 * Blocks are anonymous mmaps, so only touched pages become resident, the
 * glibc malloc arenas see none of this churn. */

typedef struct ArenaBlock {
	struct ArenaBlock *prev;
	size_t off, cap; /* usable bytes after the header */
} ArenaBlock;

typedef struct {
	ArenaBlock *cur;
} Arena;

#define ARENA_BLOCK_BYTES (256u * 1024)

static void *arena_alloc(Arena *a, size_t n) {
	n = (n + 15) & ~(size_t)15;
	if (!a->cur || a->cur->cap - a->cur->off < n) {
		size_t want = sizeof(ArenaBlock) + (n > ARENA_BLOCK_BYTES ? n : ARENA_BLOCK_BYTES);
		ArenaBlock *b =
		    mmap(NULL, want, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
		if (b == MAP_FAILED) abort(); /* out of address space: unrecoverable */
		b->prev = a->cur;
		b->off = 0;
		b->cap = want - sizeof(ArenaBlock);
		a->cur = b;
	}
	void *p = (char *)(a->cur + 1) + a->cur->off;
	a->cur->off += n;
	return p;
}

static char *arena_strndup(Arena *a, const char *s, size_t n) {
	char *p = arena_alloc(a, n + 1);
	memcpy(p, s, n);
	p[n] = 0;
	return p;
}

static char *arena_strdup(Arena *a, const char *s) {
	return arena_strndup(a, s, strlen(s));
}

/* Keeps the first block for reuse, unmaps the rest, and rewinds. */
static void arena_reset(Arena *a) {
	while (a->cur && a->cur->prev) {
		ArenaBlock *b = a->cur;
		a->cur = b->prev;
		munmap(b, sizeof *b + b->cap);
	}
	if (a->cur) a->cur->off = 0;
}

static void arena_free(Arena *a) {
	arena_reset(a);
	if (a->cur) munmap(a->cur, sizeof *a->cur + a->cur->cap);
	a->cur = NULL;
}

/* ---- small helpers ---- */

/* Growable byte buffer; always NUL-terminated, so buf.p doubles as a C
 * string. With `arena` set, growth bumps that arena (stale copies are
 * reclaimed by the owner's arena_reset) and buf_release is a no-op;
 * otherwise buf.p is malloc-owned and buf_release frees it. */
typedef struct {
	char *p;
	size_t len, cap;
	Arena *arena;
} Buf;

static void buf_append(Buf *b, const void *data, size_t n) {
	if (b->len + n + 1 > b->cap) {
		b->cap = b->cap ? b->cap : 8192;
		while (b->cap < b->len + n + 1) b->cap *= 2;
		if (b->arena) {
			char *fresh = arena_alloc(b->arena, b->cap);
			if (b->len) memcpy(fresh, b->p, b->len);
			b->p = fresh;
		} else {
			b->p = realloc(b->p, b->cap);
		}
	}
	memcpy(b->p + b->len, data, n);
	b->p[b->len += n] = 0;
}

static void buf_release(Buf *b) {
	if (!b->arena) free(b->p);
	b->p = NULL;
	b->len = b->cap = 0;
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

/* ---- HTTP transports ---- */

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
		fd = socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC, ai->ai_protocol);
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

/* Incremental byte sink: transport pushes response bytes here as they arrive
 * (per-call `ctx`, so fleet threads never share one). Returns false to abort
 * the exchange (the sink has decided the response is not worth finishing). */
typedef bool (*SinkFn)(void *ctx, const char *data, size_t n);

static bool sink_to_buf(void *ctx, const char *data, size_t n) {
	buf_append(ctx, data, n);
	return true;
}

/* Plain-HTTP request/response over `fd` (only for the OPENROUTER_URL mock
 * hook): write all of `req`, stream the response into `sink`. 0 on success. */
static int plain_exchange(int fd, const char *req, size_t reqlen, SinkFn sink, void *ctx) {
	size_t off = 0;
	ssize_t n = 1;
	char tmp[16384];
	while (off < reqlen && (n = write(fd, req + off, reqlen - off)) > 0) off += (size_t)n;
	while (n > 0 && (n = read(fd, tmp, sizeof tmp)) > 0)
		if (!sink(ctx, tmp, (size_t)n)) return -1;
	return n == 0 ? 0 : -1;
}

/* Same over TLS, with SNI and certificate + hostname verification.
 * 0 on success — including an unclean EOF after data arrived, which a
 * truncated body turns into a JSON decode failure retried upstream. */
static int tls_exchange(int fd, const char *req, size_t reqlen, SinkFn sink, void *ctx) {
	SSL *ssl = SSL_new(g_ssl_ctx);
	if (!ssl) return -1;
	SSL_set_tlsext_host_name(ssl, g_host);
	SSL_set1_host(ssl, g_host);
	SSL_set_fd(ssl, fd);
	int rc = -1;
	size_t got = 0;
	bool aborted = false;
	if (SSL_connect(ssl) == 1) {
		size_t off = 0;
		int n = 1;
		char tmp[16384];
		while (off < reqlen && (n = SSL_write(ssl, req + off, (int)(reqlen - off))) > 0)
			off += (size_t)n;
		while (!aborted && n > 0 && (n = SSL_read(ssl, tmp, sizeof tmp)) > 0) {
			got += (size_t)n;
			aborted = !sink(ctx, tmp, (size_t)n);
		}
		int err = SSL_get_error(ssl, n);
		if (!aborted && (err == SSL_ERROR_ZERO_RETURN || got > 0)) rc = 0;
	}
	SSL_free(ssl);
	return rc;
}

/* nghttp2 owns framing and HPACK; OpenSSL owns the reusable TLS connection.
 * The response is exposed to the existing parser as a tiny synthetic header
 * followed by body bytes, keeping HTTP/1.1 and HTTP/2 on the same SinkFn API. */
typedef struct {
	const uint8_t *body;
	size_t body_len, body_off;
	SinkFn sink;
	void *sink_ctx;
	int status;
	bool emitted, done;
	uint32_t error_code;
} H2Request;

typedef struct {
	int fd;
	SSL *ssl;
	nghttp2_session *session;
	bool disabled;
} H2Conn;

static _Thread_local H2Conn g_h2 = {.fd = -1};

static void h2_close(void) {
	if (g_h2.session) nghttp2_session_del(g_h2.session);
	if (g_h2.ssl) SSL_free(g_h2.ssl);
	if (g_h2.fd >= 0) close(g_h2.fd);
	g_h2.session = NULL;
	g_h2.ssl = NULL;
	g_h2.fd = -1;
}

static ssize_t h2_send(nghttp2_session *session, const uint8_t *data, size_t length, int flags,
		       void *user_data) {
	(void)session;
	(void)flags;
	H2Conn *conn = user_data;
	int n = SSL_write(conn->ssl, data, (int)length);
	if (n > 0) return n;
	int err = SSL_get_error(conn->ssl, n);
	return err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE
		   ? NGHTTP2_ERR_WOULDBLOCK
		   : NGHTTP2_ERR_CALLBACK_FAILURE;
}

static void h2_emit_status(H2Request *req) {
	if (req->emitted || !req->status) return;
	char header[48];
	int n = snprintf(header, sizeof header, "HTTP/2 %d\r\n\r\n", req->status);
	req->sink(req->sink_ctx, header, (size_t)n);
	req->emitted = true;
}

static int h2_header(nghttp2_session *session, const nghttp2_frame *frame, const uint8_t *name,
		     size_t namelen, const uint8_t *value, size_t valuelen, uint8_t flags,
		     void *user_data) {
	(void)flags;
	(void)user_data;
	if (frame->hd.type != NGHTTP2_HEADERS || namelen != 7 || memcmp(name, ":status", 7))
		return 0;
	H2Request *req = nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
	if (!req) return 0;
	char status[4] = {0};
	if (valuelen == 3) memcpy(status, value, 3);
	req->status = atoi(status);
	return 0;
}

static int h2_data(nghttp2_session *session, uint8_t flags, int32_t stream_id, const uint8_t *data,
		   size_t len, void *user_data) {
	(void)flags;
	(void)user_data;
	H2Request *req = nghttp2_session_get_stream_user_data(session, stream_id);
	if (!req) return 0;
	h2_emit_status(req);
	return req->sink(req->sink_ctx, (const char *)data, len) ? 0 : NGHTTP2_ERR_CALLBACK_FAILURE;
}

static int h2_stream_close(nghttp2_session *session, int32_t stream_id, uint32_t error_code,
			   void *user_data) {
	(void)user_data;
	H2Request *req = nghttp2_session_get_stream_user_data(session, stream_id);
	if (!req) return 0;
	h2_emit_status(req);
	req->error_code = error_code;
	req->done = true;
	return 0;
}

static ssize_t h2_body_read(nghttp2_session *session, int32_t stream_id, uint8_t *buf,
			    size_t length, uint32_t *flags, nghttp2_data_source *source,
			    void *user_data) {
	(void)session;
	(void)stream_id;
	(void)user_data;
	H2Request *req = source->ptr;
	size_t remaining = req->body_len - req->body_off;
	size_t take = remaining < length ? remaining : length;
	if (take) memcpy(buf, req->body + req->body_off, take);
	req->body_off += take;
	if (req->body_off == req->body_len) *flags |= NGHTTP2_DATA_FLAG_EOF;
	return (ssize_t)take;
}

static int h2_connect(void) {
	if (g_h2.session) return 0;
	g_h2.fd = tcp_connect();
	if (g_h2.fd < 0) return -1;
	g_h2.ssl = SSL_new(g_ssl_ctx);
	if (!g_h2.ssl) goto fail;
	SSL_set_tlsext_host_name(g_h2.ssl, g_host);
	SSL_set1_host(g_h2.ssl, g_host);
	SSL_set_fd(g_h2.ssl, g_h2.fd);
	static const unsigned char alpn[] = {2, 'h', '2'};
	SSL_set_alpn_protos(g_h2.ssl, alpn, sizeof alpn);
	if (SSL_connect(g_h2.ssl) != 1) goto fail;
	const unsigned char *selected = NULL;
	unsigned selected_len = 0;
	SSL_get0_alpn_selected(g_h2.ssl, &selected, &selected_len);
	if (selected_len != 2 || memcmp(selected, "h2", 2)) goto fail;

	nghttp2_session_callbacks *callbacks = NULL;
	if (nghttp2_session_callbacks_new(&callbacks)) goto fail;
	nghttp2_session_callbacks_set_send_callback(callbacks, h2_send);
	nghttp2_session_callbacks_set_on_header_callback(callbacks, h2_header);
	nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, h2_data);
	nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, h2_stream_close);
	int rc = nghttp2_session_client_new(&g_h2.session, callbacks, &g_h2);
	nghttp2_session_callbacks_del(callbacks);
	if (rc || nghttp2_submit_settings(g_h2.session, NGHTTP2_FLAG_NONE, NULL, 0) ||
	    nghttp2_session_send(g_h2.session))
		goto fail;
	if (g_http_trace) fprintf(stderr, "http: h2\n");
	return 0;
fail:
	h2_close();
	return -1;
}

static nghttp2_nv h2_nv(const char *name, const char *value) {
	nghttp2_nv nv = {(uint8_t *)name, (uint8_t *)value, strlen(name), strlen(value),
			 NGHTTP2_NV_FLAG_NONE};
	return nv;
}

/* One request on the current (or a fresh) HTTP/2 connection. 0 on success;
 * -2 when the request failed after response bytes were already emitted (the
 * caller must retry with a fresh parser); -1 when it failed before any byte.
 * Any failure closes the connection. */
static int h2_attempt(const char *key, const char *body, SinkFn sink, void *ctx) {
	if (h2_connect()) return -1;
	char *auth = str_fmt("Bearer %s", key);
	char content_length[32];
	snprintf(content_length, sizeof content_length, "%zu", strlen(body));
	nghttp2_nv headers[] = {
	    h2_nv(":method", "POST"),
	    h2_nv(":scheme", "https"),
	    h2_nv(":authority", g_hosthdr),
	    h2_nv(":path", g_path),
	    h2_nv("authorization", auth),
	    h2_nv("content-type", "application/json"),
	    h2_nv("accept", "text/event-stream"),
	    h2_nv("content-length", content_length),
	};
	H2Request req = {
	    .body = (const uint8_t *)body,
	    .body_len = strlen(body),
	    .sink = sink,
	    .sink_ctx = ctx,
	};
	nghttp2_data_provider provider = {
	    .source.ptr = &req,
	    .read_callback = h2_body_read,
	};
	int32_t stream_id = nghttp2_submit_request(
	    g_h2.session, NULL, headers, sizeof headers / sizeof headers[0], &provider, &req);
	free(auth);
	int rc = stream_id < 0 ? -1 : nghttp2_session_send(g_h2.session);
	char wire[16384];
	while (!rc && !req.done) {
		int n = SSL_read(g_h2.ssl, wire, sizeof wire);
		if (n <= 0) {
			rc = -1;
			break;
		}
		ssize_t used = nghttp2_session_mem_recv(g_h2.session, (uint8_t *)wire, (size_t)n);
		if (used < 0 || nghttp2_session_send(g_h2.session)) rc = -1;
	}
	if (req.error_code != NGHTTP2_NO_ERROR || !req.status) rc = -1;
	if (!rc) return 0;
	h2_close();
	return req.emitted ? -2 : -1;
}

/* HTTP/2 request with the h2_attempt result codes. An idle connection the
 * peer has since dropped fails before any response byte, so that one case
 * gets a second attempt on a fresh connection; any other failure disables
 * HTTP/2 for this thread (HTTP/1.1 takes over). */
static int h2_roundtrip(const char *key, const char *body, SinkFn sink, void *ctx) {
	if (g_h2.disabled) return -1;
	bool reused = g_h2.session != NULL;
	int rc = h2_attempt(key, body, sink, ctx);
	if (rc == -1 && reused) rc = h2_attempt(key, body, sink, ctx);
	if (rc) g_h2.disabled = true;
	return rc;
}

/* Connects and runs one request/response, streaming the response into `sink`.
 * The request bytes are staged in `scratch` (reset by the caller each turn;
 * NULL falls back to malloc). 0 on success, -1 on transport failure. */
static int http_roundtrip(const char *key, const char *body, SinkFn sink, void *ctx,
			  Arena *scratch) {
	if (g_tls && !g_h2.disabled) {
		int h2rc = h2_roundtrip(key, body, sink, ctx);
		if (h2rc == 0 || h2rc == -2) return h2rc == 0 ? 0 : -1;
		if (g_http_trace) fprintf(stderr, "http: http/1.1 fallback\n");
	}
	Buf req = {.arena = scratch};
	char *hdr = str_fmt("POST %s HTTP/1.1\r\nHost: %s\r\n"
			    "Authorization: Bearer %s\r\nContent-Type: application/json\r\n"
			    "Accept: text/event-stream\r\nContent-Length: %zu\r\n"
			    "Connection: close\r\n\r\n",
			    g_path, g_hosthdr, key, strlen(body));
	buf_append(&req, hdr, strlen(hdr));
	buf_append(&req, body, strlen(body));
	free(hdr);
	int fd = tcp_connect(), rc = -1;
	if (fd >= 0) {
		rc = g_tls ? tls_exchange(fd, req.p, req.len, sink, ctx)
			   : plain_exchange(fd, req.p, req.len, sink, ctx);
		close(fd);
	}
	buf_release(&req);
	return rc;
}

/* POSTs `body` to the configured endpoint, staging the raw exchange in
 * `scratch`. Returns the response body (chunked transfer decoded) and sets
 * *status, or NULL on any transport error. The returned body lives in
 * `scratch` too when one is given (valid until the next arena_reset), and is
 * malloc-OWNED otherwise. */
static char *api_post(const char *key, const char *body, int *status, Arena *scratch) {
	Buf raw = {.arena = scratch};
	int rc = http_roundtrip(key, body, sink_to_buf, &raw, scratch);
	if (rc != 0 || raw.len == 0) {
		buf_release(&raw);
		return NULL;
	}
	char *headers_end = memmem(raw.p, raw.len, "\r\n\r\n", 4);
	if (!headers_end || sscanf(raw.p, "HTTP/%*s %d", status) != 1) {
		buf_release(&raw);
		return NULL;
	}
	const char *body_start = headers_end + 4;
	size_t body_len = raw.len - (size_t)(body_start - raw.p);
	*headers_end = 0; /* the headers are now a C string */
	Buf out = {.arena = scratch};
	if (strcasestr(raw.p, "transfer-encoding:") && strcasestr(raw.p, "chunked"))
		chunked_decode(body_start, body_len, &out);
	else buf_append(&out, body_start, body_len);
	if (!out.p) buf_append(&out, "", 0);
	buf_release(&raw);
	return out.p;
}

/* ---- SSE streaming ----
 *
 * --stream sends "stream": true and reads the response incrementally:
 * transport bytes -> HTTP header split -> chunked-transfer decode -> SSE line
 * assembly -> delta accumulation. The result is reassembled into the EXACT
 * non-streaming response shape, so history, compaction, dispatch, and the
 * bytes of every subsequent request are unchanged. */

/* How one request attempt ended. */
enum { REQ_OK, REQ_RETRY, REQ_FAIL };

/* OpenAI-compatible providers use both numeric and textual error codes. */
static int api_error_result(const json_t *error, char *errbuf, size_t errcap) {
	json_t *code = json_object_get(error, "code");
	const char *message = json_get_str(error, "message");
	if (json_is_integer(code)) {
		long long n = (long long)json_integer_value(code);
		snprintf(errbuf, errcap, "api %lld: %s", n, message ? message : "");
		return n == 429 ? REQ_RETRY : REQ_FAIL;
	}
	const char *text = json_string_value(code);
	if (text && *text) {
		snprintf(errbuf, errcap, "api %s: %s", text, message ? message : "");
		return !strcmp(text, "429") ? REQ_RETRY : REQ_FAIL;
	}
	snprintf(errbuf, errcap, "api: %s", message ? message : "unknown error");
	return REQ_FAIL;
}

/* One tool call accumulated across deltas. Id and type take the latest value
 * seen while name and arguments concatenate across events. */
typedef struct {
	char id[128], type[32];
	Buf name, args;
} CallAcc;

/* Delta accumulator for one streamed response. */
typedef struct {
	Buf content;
	bool has_content; /* a content delta arrived (even an empty one) */
	CallAcc *calls;   /* owned; indexed by the wire "index" field */
	size_t ncalls, ccap;
	char finish[64];
	bool done;       /* [DONE] sentinel seen */
	bool decode_err; /* malformed data: payload — retryable */
	char errmsg[256];
	json_t *api_error; /* owned; in-stream {"error": ...} chunk */
} SseAccum;

/* Incremental HTTP-response state feeding the accumulator. */
typedef struct {
	bool headers_done, chunked;
	int status;
	Buf head;    /* bytes until the blank line */
	Buf line;    /* partial SSE line */
	Buf errbody; /* whole body when status != 200 */
	int ck_state;
	unsigned long ck_remaining;
	Buf ck_size;          /* partial chunk-size line */
	double last_progress; /* monotonic seconds of the last state-advancing event; 0 = unset */
	SseAccum *acc;
} HttpSse;

static double mono_now(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* The accumulator slot for wire index `idx`, growing the array (gaps
 * included, initialized to type "function") as needed. */
static CallAcc *sse_call_at(SseAccum *acc, size_t idx) {
	while (acc->ncalls <= idx) {
		if (acc->ncalls == acc->ccap) {
			acc->ccap = acc->ccap ? acc->ccap * 2 : 4;
			acc->calls = realloc(acc->calls, acc->ccap * sizeof *acc->calls);
		}
		CallAcc *e = &acc->calls[acc->ncalls++];
		memset(e, 0, sizeof *e);
		snprintf(e->type, sizeof e->type, "function");
	}
	return &acc->calls[idx];
}

/* Folds one tool_calls delta entry into its slot: id/type replace,
 * name/arguments concatenate. A missing index means slot 0; an index that is
 * negative or absurdly large is a malformed (retryable) stream, not a reason
 * to allocate that many slots. */
static void sse_merge_call(SseAccum *acc, const json_t *tc) {
	json_int_t idx = json_integer_value(json_object_get(tc, "index"));
	if (idx < 0 || idx >= SSE_MAX_CALLS) {
		acc->decode_err = true;
		snprintf(acc->errmsg, sizeof acc->errmsg,
			 "decode: tool_calls index %lld out of range", (long long)idx);
		return;
	}
	CallAcc *e = sse_call_at(acc, (size_t)idx);
	const char *id = json_get_str(tc, "id");
	if (id) snprintf(e->id, sizeof e->id, "%s", id);
	const char *type = json_get_str(tc, "type");
	if (type) snprintf(e->type, sizeof e->type, "%s", type);
	const json_t *fn = json_object_get(tc, "function");
	const char *name = json_get_str(fn, "name");
	if (name) buf_append(&e->name, name, strlen(name));
	const char *args = json_get_str(fn, "arguments");
	if (args) buf_append(&e->args, args, strlen(args));
}

/* Folds one complete SSE line (without its newline) into the accumulator.
 * Returns true when the line advanced the stream's state: a finish_reason,
 * content or tool-call delta, the [DONE] sentinel, or a terminal error.
 * Comments, keepalives, blanks and empty deltas do not count as progress. */
static bool sse_line(SseAccum *acc, const char *line) {
	if (acc->done || acc->decode_err || acc->api_error) return false;
	if (strncmp(line, "data:", 5)) return false; /* comments, keepalives, blanks */
	const char *payload = line + 5;
	while (*payload == ' ') payload++;
	if (!strcmp(payload, "[DONE]")) {
		acc->done = true;
		return true;
	}
	json_error_t jerr;
	json_t *chunk = json_loads(payload, 0, &jerr);
	if (!chunk) {
		acc->decode_err = true;
		snprintf(acc->errmsg, sizeof acc->errmsg, "decode: %s", jerr.text);
		return true;
	}
	if (json_object_get(chunk, "error")) {
		acc->api_error = json_incref(json_object_get(chunk, "error"));
		json_decref(chunk);
		return true;
	}
	bool progressed = false;
	json_t *choice = json_array_get(json_object_get(chunk, "choices"), 0);
	const char *finish = json_get_str(choice, "finish_reason");
	if (finish) {
		snprintf(acc->finish, sizeof acc->finish, "%s", finish);
		progressed = true;
	}
	json_t *delta = json_object_get(choice, "delta");
	const char *content = json_get_str(delta, "content");
	if (content) {
		acc->has_content = true;
		buf_append(&acc->content, content, strlen(content));
		progressed = true;
	}
	size_t k;
	json_t *tc;
	json_array_foreach(json_object_get(delta, "tool_calls"), k, tc) {
		sse_merge_call(acc, tc);
		progressed = true;
	}
	json_decref(chunk);
	return progressed;
}

/* De-chunked body bytes: split into lines (CRLF or LF) for the accumulator,
 * or buffer whole when the status already says this is an error body. */
static void sse_body(HttpSse *h, const char *data, size_t n) {
	if (h->status != 200) {
		buf_append(&h->errbody, data, n);
		return;
	}
	for (size_t i = 0; i < n; i++) {
		if (data[i] != '\n') {
			buf_append(&h->line, data + i, 1);
			continue;
		}
		if (h->line.len && h->line.p[h->line.len - 1] == '\r') h->line.p[--h->line.len] = 0;
		if (sse_line(h->acc, h->line.p ? h->line.p : "")) h->last_progress = mono_now();
		h->line.len = 0;
		if (h->line.p) h->line.p[0] = 0;
	}
}

/* No-progress guard: a stream that keeps the socket busy with comments or
 * empty deltas must not hold the attempt open until the socket timeout.
 * Trips at most once, recording a retryable decode failure. */
static bool sse_stalled(HttpSse *h) {
	SseAccum *acc = h->acc;
	if (h->status != 200 || acc->done || acc->decode_err || acc->api_error) return false;
	if (mono_now() - h->last_progress <= SSE_IDLE_SECONDS) return false;
	acc->decode_err = true;
	snprintf(acc->errmsg, sizeof acc->errmsg, "decode: stream stalled");
	return true;
}

/* Incremental Transfer-Encoding: chunked decoder in front of sse_body. */
static void sse_chunked(HttpSse *h, const char *data, size_t n) {
	size_t i = 0;
	while (i < n) {
		switch (h->ck_state) {
		case 0: /* chunk-size line */
			if (data[i] != '\n') {
				buf_append(&h->ck_size, data + i, 1);
				i++;
				break;
			}
			i++;
			h->ck_remaining = strtoul(h->ck_size.p ? h->ck_size.p : "0", NULL, 16);
			h->ck_size.len = 0;
			if (h->ck_size.p) h->ck_size.p[0] = 0;
			h->ck_state = h->ck_remaining ? 1 : 3;
			break;
		case 1: { /* chunk data */
			size_t take = n - i < h->ck_remaining ? n - i : h->ck_remaining;
			sse_body(h, data + i, take);
			i += take;
			h->ck_remaining -= take;
			if (!h->ck_remaining) h->ck_state = 2;
			break;
		}
		case 2: /* CRLF after chunk data */
			if (data[i++] == '\n') h->ck_state = 0;
			break;
		default: /* final chunk seen; ignore trailers */
			return;
		}
	}
}

/* SinkFn: raw transport bytes -> header split -> body routing. Returns false
 * (abort the exchange) once the no-progress guard trips. */
static bool http_sse_feed(void *ctx, const char *data, size_t n) {
	HttpSse *h = ctx;
	if (h->last_progress == 0) h->last_progress = mono_now();
	if (h->headers_done) {
		if (h->chunked) sse_chunked(h, data, n);
		else sse_body(h, data, n);
		return !sse_stalled(h);
	}
	buf_append(&h->head, data, n);
	char *split = memmem(h->head.p, h->head.len, "\r\n\r\n", 4);
	if (!split) return true;
	*split = 0;
	if (sscanf(h->head.p, "HTTP/%*s %d", &h->status) != 1) h->status = 0;
	h->chunked =
	    strcasestr(h->head.p, "transfer-encoding:") && strcasestr(h->head.p, "chunked");
	h->headers_done = true;
	const char *rest = split + 4;
	size_t restlen = h->head.len - (size_t)(rest - h->head.p);
	if (h->chunked) sse_chunked(h, rest, restlen);
	else sse_body(h, rest, restlen);
	return !sse_stalled(h);
}

static void http_sse_free(HttpSse *h) {
	free(h->head.p);
	free(h->line.p);
	free(h->errbody.p);
	free(h->ck_size.p);
	free(h->acc->content.p);
	for (size_t i = 0; i < h->acc->ncalls; i++) {
		free(h->acc->calls[i].name.p);
		free(h->acc->calls[i].args.p);
	}
	free(h->acc->calls);
	if (h->acc->api_error) json_decref(h->acc->api_error);
}

/* OWNED response in the non-streaming shape, built from a complete stream. */
static json_t *sse_synthesize(const SseAccum *acc) {
	json_t *message = json_pack("{s:s}", "role", "assistant");
	if (acc->has_content)
		json_object_set_new(message, "content",
				    json_str_lossy(acc->content.p ? acc->content.p : ""));
	if (acc->ncalls) {
		json_t *calls = json_array();
		for (size_t i = 0; i < acc->ncalls; i++) {
			const CallAcc *e = &acc->calls[i];
			json_t *fn = json_pack("{s:s}", "name", e->name.p ? e->name.p : "");
			json_object_set_new(fn, "arguments",
					    json_str_lossy(e->args.p ? e->args.p : ""));
			json_t *call = json_pack("{s:s,s:s}", "id", e->id, "type", e->type);
			json_object_set_new(call, "function", fn);
			json_array_append_new(calls, call);
		}
		json_object_set_new(message, "tool_calls", calls);
	}
	return json_pack("{s:[{s:s,s:o}]}", "choices", "finish_reason", acc->finish, "message",
			 message);
}

/* Classifies one complete response body by HTTP status and content: 429 and
 * 5xx retry, a malformed 200 body retries (a cut transfer), any other
 * malformed status fails, and a JSON body is judged by its "error" object.
 * REQ_OK hands back the OWNED parsed body. */
static int classify_body(int status, const char *body, json_t **resp_out, char *errbuf,
			 size_t errcap) {
	json_error_t jerr;
	json_t *resp = status == 429 || status >= 500 ? NULL : json_loads(body, 0, &jerr);
	if (!resp && status == 200) {
		snprintf(errbuf, errcap, "decode: %s", jerr.text);
		return REQ_RETRY;
	}
	if (!resp) {
		char *cut = str_trunc(body, ARGS_TRACE_CAP, "truncated");
		snprintf(errbuf, errcap, "http %d: %s", status, cut);
		free(cut);
		return status == 429 || status >= 500 ? REQ_RETRY : REQ_FAIL;
	}
	json_t *api_err = json_object_get(resp, "error");
	if (json_is_object(api_err)) {
		int result = api_error_result(api_err, errbuf, errcap);
		json_decref(resp);
		return result;
	}
	*resp_out = resp; /* parseable non-error body: let the choices check judge */
	return REQ_OK;
}

/* Classifies a finished (or cut) stream. REQ_OK hands back an OWNED response
 * in the non-streaming shape; REQ_RETRY/REQ_FAIL describe why in `errbuf`.
 * A transport cut surfaces as missing headers or a missing finish_reason —
 * both retryable, matching the non-streaming decode-failure class. */
static int sse_result(HttpSse *h, json_t **resp_out, char *errbuf, size_t errcap) {
	SseAccum *acc = h->acc;
	if (!h->headers_done) {
		snprintf(errbuf, errcap, "network error");
		return REQ_RETRY;
	}
	if (h->status != 200) /* non-SSE error body: classify as non-stream does */
		return classify_body(h->status, h->errbody.p ? h->errbody.p : "", resp_out, errbuf,
				     errcap);
	if (acc->api_error) return api_error_result(acc->api_error, errbuf, errcap);
	if (acc->decode_err) {
		snprintf(errbuf, errcap, "%s", acc->errmsg);
		return REQ_RETRY;
	}
	if (!acc->finish[0]) {
		snprintf(errbuf, errcap, "decode: stream ended without finish_reason");
		return REQ_RETRY;
	}
	*resp_out = sse_synthesize(acc);
	return REQ_OK;
}

/* One streamed request attempt. REQ_OK sets *resp_out (owned). */
static int request_streamed(const char *key, const char *body, json_t **resp_out, char *errbuf,
			    size_t errcap, Arena *scratch) {
	SseAccum acc = {0};
	HttpSse h = {0};
	h.acc = &acc;
	http_roundtrip(key, body, http_sse_feed, &h, scratch);
	int rc = sse_result(&h, resp_out, errbuf, errcap);
	http_sse_free(&h);
	return rc;
}

/* One non-streaming request attempt, classified the same way: transport and
 * HTTP 429/5xx and decode failures retry, an api error retries only on 429.
 * REQ_OK sets *resp_out (owned). */
static int request_json(const char *key, const char *body, json_t **resp_out, char *errbuf,
			size_t errcap, Arena *scratch) {
	int status = 0;
	char *raw = api_post(key, body, &status, scratch);
	if (!raw) {
		snprintf(errbuf, errcap, "network error");
		return REQ_RETRY;
	}
	int rc = classify_body(status, raw, resp_out, errbuf, errcap);
	if (!scratch) free(raw);
	return rc;
}

/* ---- tools ---- */

/* Runs `cmd` via bash -c in `cwd`. Owned combined stdout+stderr; a nonzero
 * exit is reported in-band with the contract's "exit error:" prefix so the
 * model sees the failure alongside the output. */
static char *tool_bash(const char *cwd, const char *cmd) {
	int fds[2]; /* close-on-exec: the child keeps only the dup'd ends */
	if (pipe2(fds, O_CLOEXEC)) return str_fmt("error: pipe: %s", strerror(errno));
	pid_t pid = fork();
	if (pid < 0) {
		close(fds[0]);
		close(fds[1]);
		return str_fmt("error: fork: %s", strerror(errno));
	}
	if (pid == 0) {
		if (chdir(cwd)) _exit(127);
		int devnull =
		    open("/dev/null", O_RDONLY); /* commands never read the agent's stdin */
		if (devnull >= 0) dup2(devnull, 0);
		dup2(fds[1], 1);
		dup2(fds[1], 2);
		const char *shell = getenv("AGENT_SHELL");
		if (!shell || !*shell) shell = "bash";
		execlp(shell, shell, "-c", cmd, (char *)NULL);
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
	FILE *f = fopen(path, "rbe");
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
	FILE *f = fopen(path, "wbe");
	free(path);
	if (!f) return -1;
	size_t written = fwrite(data, 1, n, f);
	return (fclose(f) || written != n) ? -1 : 0;
}

/* Replaces the single exact occurrence of `old` in cwd/rel with `new_`.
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

/* Rejects explicit traversal in file-tool paths. Symlinks and bash remain OS
 * paths; this is an input check, not a filesystem sandbox. */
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
	if (!args) return str_fmt("bad arguments: %s", jerr.text);
	if (!json_is_object(args)) {
		json_decref(args);
		return strdup("bad arguments: not a JSON object");
	}
	const char *cmd = json_get_str(args, "cmd"), *content = json_get_str(args, "content");
	const char *path = json_get_str(args, "path");
	const char *old = json_get_str(args, "old_string"),
		   *new_ = json_get_str(args, "new_string");
	bool file_tool = !strcmp(name, "read") || !strcmp(name, "write") || !strcmp(name, "edit");
	char *out;
	const char *missing = NULL;
	if (!strcmp(name, "bash") && !cmd) missing = "cmd";
	if (file_tool && (!path || !*path)) missing = "path";
	if (!strcmp(name, "write") && !content) missing = "content";
	if (!strcmp(name, "edit") && !old) missing = "old_string";
	if (!strcmp(name, "edit") && !new_) missing = "new_string";
	if (missing) {
		out = str_fmt("error: missing argument for %s (%s)", name, missing);
	} else if (!strcmp(name, "bash")) {
		out = tool_bash(cwd, cmd);
	} else if (file_tool && path_escapes(path)) {
		out = strdup("error: path escapes working directory");
	} else if (!strcmp(name, "read")) {
		out = file_read(cwd, path, NULL);
		if (!out) out = str_fmt("error: %s: %s", path, strerror(errno));
	} else if (!strcmp(name, "write")) {
		int rc = file_write(cwd, path, content, strlen(content));
		out = rc ? str_fmt("error: %s: %s", path, strerror(errno))
			 : str_fmt("wrote %s", path);
	} else if (!strcmp(name, "edit")) {
		out = tool_edit(cwd, path, old, new_);
	} else {
		out = str_fmt("unknown tool %s", name);
	}
	json_decref(args);
	return out;
}

/* Tool table: name, description, then property-name/description pairs.
 * Every declared property is a required string. */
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

/* ---- typed history: arena-backed message records ----
 *
 * The conversation lives as plain C records in the agent's arena; jansson is
 * only rebuilt from them once per request (and stays the wire codec). The
 * Role discriminant makes each record a tagged union: tool_call_id exists
 * only on ROLE_TOOL, calls[] only on ROLE_ASSISTANT, and the checked
 * accessors below refuse the wrong variant instead of reading garbage. */

typedef enum { ROLE_SYSTEM, ROLE_USER, ROLE_ASSISTANT, ROLE_TOOL } Role;

typedef struct {
	const char *id, *name;
	const char *args; /* rewritten in place by compaction */
} CallRec;

typedef struct {
	Role role;
	const char *content;      /* NULL = field absent on the wire */
	const char *tool_call_id; /* ROLE_TOOL only */
	CallRec *calls;           /* ROLE_ASSISTANT only */
	size_t ncalls;
} MsgRec;

/* Distinct index kinds as distinct structs, so a message position can never
 * be handed where a tool-call position belongs (or vice versa) without the
 * compiler noticing. */
typedef struct {
	size_t v;
} MsgIdx;

/* Handle = index + generation (structures.md S1). The generation advances on
 * every structural edit (remove/insert), so a handle held across compaction
 * dereferences to NULL instead of some shifted, wrong message. Appends do
 * not shift positions and leave handles valid. */
typedef struct {
	uint32_t idx, gen;
} MsgHandle;

typedef struct {
	MsgRec *msgs; /* arena-backed vector */
	size_t len, cap;
	uint32_t gen;
	Arena *arena;
} History;

/* Appended zeroed record. NOTE: the returned pointer is invalidated by the
 * NEXT push (the vector may move) — hold a MsgHandle across pushes instead. */
static MsgRec *history_push(History *h, Role role) {
	if (h->len == h->cap) {
		size_t cap = h->cap ? h->cap * 2 : 16;
		MsgRec *fresh = arena_alloc(h->arena, cap * sizeof *fresh);
		if (h->len) memcpy(fresh, h->msgs, h->len * sizeof *fresh);
		h->msgs = fresh;
		h->cap = cap;
	}
	MsgRec *m = &h->msgs[h->len++];
	memset(m, 0, sizeof *m);
	m->role = role;
	return m;
}

static MsgRec *history_at(History *h, MsgIdx i) {
	return i.v < h->len ? &h->msgs[i.v] : NULL;
}

static MsgHandle history_handle(const History *h, MsgIdx i) {
	return (MsgHandle){.idx = (uint32_t)i.v, .gen = h->gen};
}

/* NULL when the handle predates a structural edit (stale generation). */
static MsgRec *history_deref(History *h, MsgHandle hd) {
	if (hd.gen != h->gen) return NULL;
	return history_at(h, (MsgIdx){hd.idx});
}

/* Checked variant accessors: the wrong role yields empty, never garbage. */
static const char *msg_tool_call_id(const MsgRec *m) {
	return m->role == ROLE_TOOL ? m->tool_call_id : NULL;
}

static CallRec *msg_calls(const MsgRec *m, size_t *n) {
	if (m->role != ROLE_ASSISTANT) {
		*n = 0;
		return NULL;
	}
	*n = m->ncalls;
	return m->calls;
}

/* ---- deterministic history compaction ---- */

/* Budget contribution of one message: its content plus every tool
 * call's function name and arguments — a fat write/edit payload lives in the
 * arguments, not the content. */
static size_t msg_budget_bytes(const MsgRec *m) {
	size_t total = m->content ? strlen(m->content) : 0, ncalls;
	const CallRec *calls = msg_calls(m, &ncalls);
	for (size_t k = 0; k < ncalls; k++) total += strlen(calls[k].name) + strlen(calls[k].args);
	return total;
}

static size_t history_budget_bytes(const History *h) {
	size_t total = 0;
	for (size_t i = 0; i < h->len; i++) total += msg_budget_bytes(&h->msgs[i]);
	return total;
}

/* Replaces *field with its first COMPACT_TOOL_CAP bytes plus the
 * "...[compacted]" tag; short or absent values are left alone. */
static void compact_str(Arena *a, const char **field) {
	if (!*field || strlen(*field) <= COMPACT_TOOL_CAP) return;
	char *cut = str_trunc(*field, COMPACT_TOOL_CAP, "compacted");
	*field = arena_strdup(a, cut);
	free(cut);
}

/* Step 1 for one message: shrink a tool result and every tool-call argument. */
static void compact_message(Arena *a, MsgRec *m) {
	if (m->role == ROLE_TOOL) compact_str(a, &m->content);
	size_t ncalls;
	CallRec *calls = msg_calls(m, &ncalls);
	for (size_t k = 0; k < ncalls; k++) compact_str(a, &calls[k].args);
}

static bool msg_is_marker(const MsgRec *m) {
	return m->role == ROLE_USER && m->content && !strcmp(m->content, COMPACT_MARK);
}

/* If truncation is insufficient, remove the oldest (assistant, tool*) group
 * and maintain the single marker message at index 2. False means the layout
 * is unexpected or only protected messages remain. Never removes the system
 * message, first user message, or protected tail, and never splits a group. */
static bool drop_oldest_group(History *h, bool *marked) {
	size_t n = h->len;
	if (n <= COMPACT_KEEP_LAST) return false;
	size_t protected_from = n - COMPACT_KEEP_LAST;
	size_t lo = *marked ? 3 : 2, hi = lo + 1;
	if (lo >= protected_from || h->msgs[lo].role != ROLE_ASSISTANT) return false;
	while (hi < protected_from && h->msgs[hi].role == ROLE_TOOL) hi++;
	if (hi < n && h->msgs[hi].role == ROLE_TOOL) return false; /* straddles the tail */
	memmove(h->msgs + lo, h->msgs + hi, (n - hi) * sizeof *h->msgs);
	h->len -= hi - lo;
	h->gen++;
	if (!*marked) {
		history_push(h, ROLE_USER); /* grow by one, then shift up */
		memmove(h->msgs + 3, h->msgs + 2, (h->len - 3) * sizeof *h->msgs);
		h->msgs[2] = (MsgRec){.role = ROLE_USER, .content = COMPACT_MARK};
		h->gen++;
		*marked = true;
	}
	return true;
}

static void history_compact(History *h) {
	/* Step 1: shrink every tool result and tool-call argument older than the
	 * last COMPACT_KEEP_LAST messages, unconditionally, even when the history
	 * is under budget. Determinism requires it. */
	for (size_t i = 0; i + COMPACT_KEEP_LAST < h->len; i++)
		compact_message(h->arena, &h->msgs[i]);
	/* Step 2: only if still over budget, drop the oldest groups. */
	if (history_budget_bytes(h) <= COMPACT_BUDGET) return;
	bool marked = h->len > 2 && msg_is_marker(&h->msgs[2]);
	while (history_budget_bytes(h) > COMPACT_BUDGET)
		if (!drop_oldest_group(h, &marked)) break;
}

/* ---- wire serialization: records -> jansson, once per request ---- */

static json_t *msg_to_json(const MsgRec *m) {
	static const char *const role_names[] = {"system", "user", "assistant", "tool"};
	json_t *o = json_object();
	json_object_set_new(o, "role", json_string(role_names[m->role]));
	const char *id = msg_tool_call_id(m);
	if (id) json_object_set_new(o, "tool_call_id", json_string(id));
	if (m->content) json_object_set_new(o, "content", json_str_lossy(m->content));
	size_t ncalls;
	const CallRec *calls = msg_calls(m, &ncalls);
	if (ncalls) {
		json_t *arr = json_array();
		for (size_t k = 0; k < ncalls; k++) {
			json_t *fn = json_pack("{s:s}", "name", calls[k].name);
			json_object_set_new(fn, "arguments", json_str_lossy(calls[k].args));
			json_t *call =
			    json_pack("{s:s,s:s}", "id", calls[k].id, "type", "function");
			json_object_set_new(call, "function", fn);
			json_array_append_new(arr, call);
		}
		json_object_set_new(o, "tool_calls", arr);
	}
	return o;
}

static json_t *history_to_json(const History *h) {
	json_t *arr = json_array();
	for (size_t i = 0; i < h->len; i++) json_array_append_new(arr, msg_to_json(&h->msgs[i]));
	return arr;
}

/* ---- the loop ---- */

/* Full-jitter backoff: base/2 + unit * base/2 with base = min(2^attempt, 30)
 * seconds and `unit` uniform in [0, 1). Never zero, never above base. */
static double backoff_seconds(int attempt, double unit) {
	double base = attempt >= 5 ? 30.0 : (double)(1u << (unsigned)attempt);
	return base / 2 + unit * (base / 2);
}

/* Per-thread random unit, seeded from the clock and the thread id so fleet
 * agents that fail together do not retry in lockstep. Decorrelation only. */
static double rand_unit(void) {
	static _Thread_local unsigned seed;
	if (!seed) {
		struct timespec ts;
		clock_gettime(CLOCK_REALTIME, &ts);
		seed = (unsigned)ts.tv_nsec ^ (unsigned)(uintptr_t)pthread_self() ^ 1u;
	}
	return (double)rand_r(&seed) / ((double)RAND_MAX + 1.0);
}

static void retry_backoff(int attempt) {
	double s = backoff_seconds(attempt, rand_unit());
	struct timespec ts = {(time_t)s, (long)((s - (double)(time_t)s) * 1e9)};
	nanosleep(&ts, NULL);
}

static void tls_cleanup(void) {
	SSL_CTX_free(g_ssl_ctx);
	g_ssl_ctx = NULL;
	OPENSSL_cleanup();
}

#ifndef TEST

/* ---- agent loop, runnable N times per process ---- */

typedef struct {
	const char *cwd;
	FILE *out, *err; /* stdout/stderr in single mode, agent.log in fleet */
} Agent;

/* Process-wide, read-only after CLI/env parsing (fleet threads share them;
 * everything mutable — history, tools, buffers, connections — is per agent,
 * since jansson refcounts are not atomic). */
static const char *g_key, *g_model = DEFAULT_MODEL, *g_prompt = "";
static bool g_stream; /* --stream; off by default, so the body stays {model, messages, tools} */
/* The tools array never changes: dumped by jansson once at startup, its bytes
 * are spliced into every request body — one copy per process, not one tree
 * per agent. */
static const char *g_tools_json = "[]";

/* Runs one request with the full retry budget and capped exponential backoff.
 * Returns the OWNED response, or NULL with the last error in `errbuf` (a
 * non-transient api error, or transient failures exhausting the budget). */
static json_t *request_with_retries(const char *body, char *errbuf, size_t errcap, Arena *scratch) {
	json_t *resp = NULL;
	for (int attempt = 0; attempt <= MAX_RETRIES; attempt++) {
		int rc = g_stream ? request_streamed(g_key, body, &resp, errbuf, errcap, scratch)
				  : request_json(g_key, body, &resp, errbuf, errcap, scratch);
		if (rc == REQ_OK) return resp;
		if (rc == REQ_FAIL) return NULL;
		if (attempt < MAX_RETRIES) retry_backoff(attempt); /* no sleep after the last try */
	}
	return NULL;
}

/* Copies the wire fields of one response tool call into the assistant's
 * echo record — only id/name/arguments; provider extras are dropped so the
 * next request's bytes stay canonical. */
static void echo_call(Arena *arena, CallRec *slot, const json_t *call) {
	const json_t *fn = json_object_get(call, "function");
	slot->id = arena_strdup(arena, json_get_str(call, "id") ?: "");
	slot->name = arena_strdup(arena, json_get_str(fn, "name") ?: "");
	slot->args = arena_strdup(arena, json_get_str(fn, "arguments") ?: "");
}

static int agent_run(const Agent *a) {
	Arena arena = {0};   /* whole-run: history records and strings */
	Arena scratch = {0}; /* one turn's request/response bytes; reset per turn */
	History hist = {.arena = &arena};
	history_push(&hist, ROLE_SYSTEM)->content = SYSTEM_PROMPT;
	history_push(&hist, ROLE_USER)->content = g_prompt;
	int code = 1;

	for (int turn = 0; turn < MAX_TURNS; turn++) {
		history_compact(&hist);
		/* Body = jansson dump of {model, messages} with the static
		 * tools bytes (and the stream flag) spliced in before the
		 * closing brace — byte-identical to dumping one object, since
		 * every fragment is jansson-encoded. */
		json_t *req =
		    json_pack("{s:s,s:o}", "model", g_model, "messages", history_to_json(&hist));
		char *base = json_dumps(req, JSON_COMPACT);
		json_decref(req);
		Buf body = {.arena = &scratch};
		buf_append(&body, base, strlen(base) - 1); /* all but the final '}' */
		free(base);
		buf_append(&body, ",\"tools\":", 9);
		buf_append(&body, g_tools_json, strlen(g_tools_json));
		if (g_stream) buf_append(&body, ",\"stream\":true", 14);
		buf_append(&body, "}", 1);

		char lasterr[512] = "";
		json_t *resp = request_with_retries(body.p, lasterr, sizeof lasterr, &scratch);
		arena_reset(&scratch); /* this turn's wire bytes, gone at once */
		if (!resp) {
			fprintf(a->err, "failed: %s\n", lasterr);
			goto done;
		}
		json_t *choices = json_object_get(resp, "choices");
		if (json_array_size(choices) == 0) {
			fprintf(a->err, "no choices\n");
			json_decref(resp);
			goto done;
		}
		json_t *msg = json_object_get(json_array_get(choices, 0), "message");
		const char *content = json_get_str(msg, "content");
		json_t *calls = json_object_get(msg, "tool_calls");
		size_t ncalls = json_is_array(calls) ? json_array_size(calls) : 0;

		/* Echo the assistant turn into the typed history. The record
		 * is completed BEFORE any further push: a later push may move
		 * the vector, so the raw pointer must not outlive it. */
		MsgRec *assistant = history_push(&hist, ROLE_ASSISTANT);
		if (content && *content) assistant->content = arena_strdup(&arena, content);
		if (ncalls) {
			CallRec *slots = arena_alloc(&arena, ncalls * sizeof *slots);
			for (size_t k = 0; k < ncalls; k++)
				echo_call(&arena, &slots[k], json_array_get(calls, k));
			assistant->calls = slots;
			assistant->ncalls = ncalls;
		}
		if (ncalls == 0) {
			fprintf(a->out, "%s\n", content ? content : "");
			json_decref(resp);
			code = 0;
			goto done;
		}
		/* Address the assistant by handle from here on: each push below
		 * may move the record vector, and the handle stays valid across
		 * appends (only structural edits invalidate it). */
		MsgHandle assistant_hd = history_handle(&hist, (MsgIdx){hist.len - 1});
		for (size_t k = 0; k < ncalls; k++) {
			CallRec call = history_deref(&hist, assistant_hd)->calls[k];
			char *out = tool_dispatch(a->cwd, call.name, call.args);
			char *args_cut = str_trunc(call.args, ARGS_TRACE_CAP, "truncated");
			fprintf(a->err, "\xc2\xb7 %s(%s) -> %zu bytes\n", call.name, args_cut,
				strlen(out));
			free(args_cut);
			char *result = str_trunc(out, TOOL_RESULT_CAP, "truncated");
			free(out);
			MsgRec *tool_msg = history_push(&hist, ROLE_TOOL);
			tool_msg->tool_call_id = call.id;
			tool_msg->content = arena_strdup(&arena, result);
			free(result);
		}
		json_decref(resp);
	}
	fprintf(a->err, "turn limit\n");
done:
	h2_close();
	arena_free(&arena);
	arena_free(&scratch);
	return code;
}

/* ---- fleet mode: N agents, one process, one thread each ---- */

typedef struct {
	int code;
	char *wd; /* owned: <fleetdir>/aN */
	pthread_t tid;
} FleetSlot;

/* Records the agent's exit code as <wd>/exit for the harness. */
static void fleet_write_exit(const char *wd, int code) {
	char *path = str_fmt("%s/exit", wd);
	FILE *exitf = fopen(path, "we");
	free(path);
	if (!exitf) return;
	fprintf(exitf, "%d\n", code);
	fclose(exitf);
}

static void *fleet_thread(void *arg) {
	FleetSlot *slot = arg;
	slot->code = 1;
	mkdir(slot->wd, 0777); /* may already exist (seeded) */
	char *path = str_fmt("%s/agent.log", slot->wd);
	FILE *log = fopen(path, "we");
	free(path);
	if (log) {
		setvbuf(log, NULL, _IOLBF, 0);
		Agent a = {.cwd = slot->wd, .out = log, .err = log};
		slot->code = agent_run(&a);
		fclose(log);
	}
	fleet_write_exit(slot->wd, slot->code);
	return NULL;
}

static int run_fleet(int n, const char *dir) {
	mkdir(dir, 0777);
	FleetSlot *slots = calloc((size_t)n, sizeof *slots);
	pthread_attr_t attr; /* the loop is shallow and iterative; 8MB default */
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 256 * 1024);
	for (int i = 0; i < n; i++) {
		slots[i].wd = str_fmt("%s/a%d", dir, i + 1);
		if (pthread_create(&slots[i].tid, &attr, fleet_thread, &slots[i])) {
			/* mark the slot failed instead of tearing the fleet down */
			fprintf(stderr, "a%d: spawn failed\n", i + 1);
			slots[i].tid = 0;
			slots[i].code = 1;
			mkdir(slots[i].wd, 0777);
			fleet_write_exit(slots[i].wd, 1);
		}
	}
	pthread_attr_destroy(&attr);
	int worst = 0;
	for (int i = 0; i < n; i++) {
		if (slots[i].tid) pthread_join(slots[i].tid, NULL);
		if (slots[i].code) worst = 1;
		free(slots[i].wd);
	}
	free(slots);
	return worst;
}

int main(int argc, char **argv) {
	const char *cwd = ".", *fleet_dir = NULL;
	const char *model = getenv("MODEL");
	if (model && *model) g_model = model;
	int argi = 1, fleet_n = 0;
	for (; argi < argc; argi++) {
		if (!strcmp(argv[argi], "-C") && argi + 1 < argc) cwd = argv[++argi];
		else if (!strcmp(argv[argi], "-m") && argi + 1 < argc) g_model = argv[++argi];
		else if (!strcmp(argv[argi], "--stream")) g_stream = true;
		else if (!strcmp(argv[argi], "--fleet") && argi + 1 < argc)
			fleet_n = atoi(argv[++argi]);
		else break;
	}
	if (fleet_n > 0) {
		if (argi >= argc) {
			fprintf(stderr, "--fleet needs: N <fleetdir> <prompt>\n");
			return 1;
		}
		fleet_dir = argv[argi++];
	}
	g_key = getenv("OPENAI_API_KEY");
	if (!g_key || !*g_key) g_key = getenv("OPENROUTER_API_KEY");
	if (!g_key || !*g_key) g_key = getenv("BAI_API_KEY");
	if (!g_key || !*g_key) {
		fprintf(stderr, "no API key (set OPENAI_API_KEY)\n");
		return 1;
	}
	Buf prompt = {0};
	buf_append(&prompt, "", 0);
	for (; argi < argc; argi++) {
		if (prompt.len) buf_append(&prompt, " ", 1);
		buf_append(&prompt, argv[argi], strlen(argv[argi]));
	}
	g_prompt = prompt.p;
	signal(SIGPIPE, SIG_IGN);
	const char *url = getenv("OPENAI_URL");
	if (!url || !*url) url = getenv("OPENROUTER_URL");
	if (!url || !*url) url = getenv("BAI_URL");
	if (url && *url) endpoint_parse(url);
	g_http_trace = getenv("AGENT_HTTP_TRACE") != NULL;
	if (g_tls) {
		g_ssl_ctx = SSL_CTX_new(TLS_client_method());
		SSL_CTX_set_default_verify_paths(g_ssl_ctx);
		SSL_CTX_set_verify(g_ssl_ctx, SSL_VERIFY_PEER, NULL);
	}
	json_t *tools = tools_build();
	g_tools_json = json_dumps(tools, JSON_COMPACT);
	json_decref(tools);
	int code;
	if (fleet_n > 0) {
		code = run_fleet(fleet_n, fleet_dir);
	} else {
		Agent a = {.cwd = cwd, .out = stdout, .err = stderr};
		code = agent_run(&a);
	}
	tls_cleanup();
	return code;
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

static void t_push(History *h, Role role, const char *content) {
	history_push(h, role)->content = arena_strdup(h->arena, content);
}

/* Assistant message with one write tool call carrying `args`. */
static void t_push_call(History *h, const char *args) {
	CallRec *call = arena_alloc(h->arena, sizeof *call);
	call->id = "c";
	call->name = "write";
	call->args = arena_strdup(h->arena, args);
	MsgRec *m = history_push(h, ROLE_ASSISTANT);
	m->calls = call;
	m->ncalls = 1;
}

/* Feeds an entire fixture through the incremental parser in `piece`-sized
 * slices, exercising every split boundary path. */
static void sse_feed_pieces(HttpSse *h, const char *fixture, size_t piece) {
	size_t len = strlen(fixture);
	for (size_t off = 0; off < len; off += piece)
		http_sse_feed(h, fixture + off, len - off < piece ? len - off : piece);
}

/* Canonical (sorted-key, compact) dump of a json value; owned. */
static char *t_canon(json_t *j) {
	return json_dumps(j, JSON_COMPACT | JSON_SORT_KEYS);
}

int main(void) {
	(void)api_post;
	(void)request_streamed;
	(void)request_json;
	(void)retry_backoff;
	(void)tls_cleanup;
	const char *d = "/tmp/minagent-c-test";

	/* Exact edit succeeds once and rejects ambiguous replacements. */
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

	/* File tools reject absolute paths and explicit parent traversal. */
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

	/* Old tool results shrink even while the total history is under budget;
	 * even when the whole history is far under budget */
	char kb[1001];
	memset(kb, 'y', 1000);
	kb[1000] = 0;
	Arena ar0 = {0};
	History h0 = {.arena = &ar0};
	t_push(&h0, ROLE_SYSTEM, "sys");
	t_push(&h0, ROLE_USER, "first task");
	for (int i = 0; i < 5; i++) { /* 12 msgs total, ~5KB << budget */
		t_push(&h0, ROLE_ASSISTANT, "calling tool");
		t_push(&h0, ROLE_TOOL, kb);
	}
	history_compact(&h0);
	const char *c = h0.msgs[3].content;
	CHECK(c && strlen(c) == 514 && strstr(c, "...[compacted]"),
	      "0: old tool shrunk under budget");
	c = h0.msgs[5].content;
	CHECK(c && strlen(c) == 514, "0: last pre-window tool shrunk too");
	c = h0.msgs[7].content;
	CHECK(c && strlen(c) == 1000, "0: tool inside last 6 untouched");
	CHECK(h0.len == 12 && !msg_is_marker(&h0.msgs[2]), "0: nothing removed, no marker");
	arena_free(&ar0);

	/* Truncating old tool results can bring the history under budget. */
	char *big = malloc(10001);
	memset(big, 'x', 10000);
	big[10000] = 0;
	Arena arA = {0};
	History hA = {.arena = &arA};
	t_push(&hA, ROLE_SYSTEM, "sys");
	t_push(&hA, ROLE_USER, "first task");
	for (int i = 0; i < 20; i++) {
		t_push(&hA, ROLE_ASSISTANT, "calling tool");
		t_push(&hA, ROLE_TOOL, big);
	}
	size_t n0 = hA.len;
	history_compact(&hA);
	CHECK(history_budget_bytes(&hA) <= COMPACT_BUDGET, "A: budget respected");
	CHECK(hA.len == n0, "A: no messages removed");
	c = hA.msgs[3].content;
	CHECK(c && strlen(c) == 514 && strstr(c, "...[compacted]"), "A: old tool truncated");
	c = hA.msgs[n0 - 1].content;
	CHECK(c && strlen(c) == 10000, "A: recent tool untouched");
	arena_free(&arA);

	/* Very large histories also drop complete old assistant/tool groups. */
	big[5000] = 0;
	Arena arB = {0};
	History hB = {.arena = &arB};
	t_push(&hB, ROLE_SYSTEM, "sys");
	t_push(&hB, ROLE_USER, "first task");
	for (int i = 0; i < 300; i++) {
		t_push(&hB, ROLE_ASSISTANT, "calling tool");
		t_push(&hB, ROLE_TOOL, big);
	}
	size_t N = hB.len;
	char *last6[6]; /* wire dumps: pins serialization AND protected-tail bytes */
	for (int i = 0; i < 6; i++) {
		json_t *o = msg_to_json(&hB.msgs[N - 6 + (size_t)i]);
		last6[i] = json_dumps(o, JSON_COMPACT);
		json_decref(o);
	}
	history_compact(&hB);
	CHECK(history_budget_bytes(&hB) <= COMPACT_BUDGET, "B: budget respected");
	CHECK(hB.msgs[0].role == ROLE_SYSTEM, "B: system kept");
	CHECK(hB.msgs[1].role == ROLE_USER && !strcmp(hB.msgs[1].content, "first task"),
	      "B: first user kept");
	CHECK(msg_is_marker(&hB.msgs[2]), "B: marker at index 2");
	CHECK(hB.msgs[3].role == ROLE_ASSISTANT, "B: groups still start with assistant");
	size_t M = hB.len;
	CHECK(M < N, "B: messages removed");
	for (int i = 0; i < 6; i++) { /* last 6 byte-identical on the wire, in order */
		json_t *o = msg_to_json(&hB.msgs[M - 6 + (size_t)i]);
		char *now = json_dumps(o, JSON_COMPACT);
		json_decref(o);
		CHECK(!strcmp(now, last6[i]), "B: last-6 message intact");
		free(now);
	}
	int markers = 0;
	for (size_t i = 0; i < M; i++)
		if (msg_is_marker(&hB.msgs[i])) markers++;
	CHECK(markers == 1, "B: exactly one marker");

	/* Recompaction reuses the existing marker. */
	for (int i = 0; i < 300; i++) {
		t_push(&hB, ROLE_ASSISTANT, "calling tool");
		t_push(&hB, ROLE_TOOL, big);
	}
	history_compact(&hB);
	CHECK(history_budget_bytes(&hB) <= COMPACT_BUDGET, "C: budget respected");
	markers = 0;
	for (size_t i = 0; i < hB.len; i++)
		if (msg_is_marker(&hB.msgs[i])) markers++;
	CHECK(markers == 1, "C: marker not duplicated");
	arena_free(&arB);
	for (int i = 0; i < 6; i++) free(last6[i]);

	/* Tool-call arguments count toward the budget and
	 * age-truncate like tool results once older than the last 6 */
	char *fat = malloc(40001);
	memset(fat, 'z', 40000);
	fat[40000] = 0;
	Arena arD = {0};
	History hD = {.arena = &arD};
	t_push(&hD, ROLE_SYSTEM, "sys");
	t_push(&hD, ROLE_USER, "first task");
	t_push_call(&hD, fat); /* index 2: will age out */
	t_push(&hD, ROLE_TOOL, "wrote x");
	for (int i = 0; i < 4; i++) {
		t_push(&hD, ROLE_ASSISTANT, "calling tool");
		t_push(&hD, ROLE_TOOL, "ok");
	}
	t_push_call(&hD, fat); /* index 12: inside last 6 */
	t_push(&hD, ROLE_TOOL, "wrote y");
	size_t before = history_budget_bytes(&hD);
	CHECK(before > 80000, "D: arguments counted in budget");
	history_compact(&hD);
	c = hD.msgs[2].calls[0].args;
	CHECK(c && strlen(c) == 514 && strstr(c, "...[compacted]"),
	      "D: old fat argument truncated");
	c = hD.msgs[12].calls[0].args;
	CHECK(c && strlen(c) == 40000, "D: recent fat argument untouched");
	CHECK(history_budget_bytes(&hD) < before, "D: budget shrank");
	CHECK(hD.len == 14 && !msg_is_marker(&hD.msgs[2]), "D: nothing removed, no marker");
	arena_free(&arD);
	free(big);
	free(fat);

	/* Arena: cross-block allocation, strdup, and reset-then-reuse */
	Arena ar = {0};
	char *small = arena_strdup(&ar, "alpha");
	char *huge = arena_alloc(&ar, 3u * ARENA_BLOCK_BYTES); /* forces a second block */
	memset(huge, 'h', 3u * ARENA_BLOCK_BYTES);
	CHECK(!strcmp(small, "alpha") && huge[3u * ARENA_BLOCK_BYTES - 1] == 'h',
	      "arena: allocations independent across blocks");
	arena_reset(&ar);
	char *reused = arena_strdup(&ar, "beta");
	CHECK(!strcmp(reused, "beta"), "arena: usable after reset");
	arena_free(&ar);

	/* Typed handles: a structural edit makes an old handle dereference NULL */
	Arena arH = {0};
	History hH = {.arena = &arH};
	t_push(&hH, ROLE_SYSTEM, "s");
	t_push(&hH, ROLE_USER, "u");
	for (int i = 0; i < 5; i++) { /* 12 msgs: two groups sit before the tail */
		t_push(&hH, ROLE_ASSISTANT, "a");
		t_push(&hH, ROLE_TOOL, "t");
	}
	MsgIdx lastmsg = {hH.len - 1};
	MsgHandle hd = history_handle(&hH, lastmsg);
	CHECK(history_deref(&hH, hd) == history_at(&hH, lastmsg), "handle: live deref works");
	bool marked = false;
	CHECK(drop_oldest_group(&hH, &marked), "handle: a group can drop");
	CHECK(history_deref(&hH, hd) == NULL, "handle: stale after structural edit");
	CHECK(msg_is_marker(&hH.msgs[2]), "handle: marker inserted");
	size_t nc = 99;
	CHECK(msg_calls(&hH.msgs[0], &nc) == NULL && nc == 0,
	      "accessor: calls refuse non-assistant");
	CHECK(msg_tool_call_id(&hH.msgs[0]) == NULL, "accessor: tool_call_id refuses non-tool");
	arena_free(&arH);

	/* Wire serialization: exact key order per role, pinned byte-for-byte */
	Arena arS = {0};
	History hS = {.arena = &arS};
	t_push(&hS, ROLE_SYSTEM, "sys");
	MsgRec *toolrec = history_push(&hS, ROLE_TOOL);
	toolrec->tool_call_id = "c1";
	toolrec->content = "out";
	t_push_call(&hS, "{}");
	hS.msgs[2].content = "hi";
	json_t *wirej = history_to_json(&hS);
	char *dump = json_dumps(wirej, JSON_COMPACT);
	json_decref(wirej);
	CHECK(!strcmp(dump, "[{\"role\":\"system\",\"content\":\"sys\"},"
			    "{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"out\"},"
			    "{\"role\":\"assistant\",\"content\":\"hi\",\"tool_calls\":"
			    "[{\"id\":\"c\",\"type\":\"function\",\"function\":"
			    "{\"name\":\"write\",\"arguments\":\"{}\"}}]}]"),
	      dump);
	free(dump);
	arena_free(&arS);

	/* SSE assembly handles chunked transfer, CRLF and LF lines, a comment
	 * keepalive, content and tool-call arguments split across events */
	const char *sse_hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
			      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
	const char *sse_ok =
	    ": keepalive\r\n"
	    "\r\n"
	    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"}}]}\r\n"
	    "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n"
	    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_9\","
	    "\"type\":\"function\",\"function\":{\"name\":\"ba\"}}]}}]}\n"
	    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,"
	    "\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"cmd\\\":\"}}]}}]}\n"
	    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,"
	    "\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]}}]}\n"
	    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n"
	    "data: [DONE]\n";
	Buf wire = {0};
	buf_append(&wire, sse_hdr, strlen(sse_hdr));
	size_t half = strlen(sse_ok) / 2; /* two chunks, split mid-event */
	char *frame = str_fmt("%zx\r\n", half);
	buf_append(&wire, frame, strlen(frame));
	free(frame);
	buf_append(&wire, sse_ok, half);
	buf_append(&wire, "\r\n", 2);
	frame = str_fmt("%zx\r\n", strlen(sse_ok) - half);
	buf_append(&wire, frame, strlen(frame));
	free(frame);
	buf_append(&wire, sse_ok + half, strlen(sse_ok) - half);
	buf_append(&wire, "\r\n0\r\n\r\n", 7);
	for (size_t piece = 1; piece <= 7; piece += 6) { /* 1B and 7B transport slices */
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		sse_feed_pieces(&h, wire.p, piece);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_OK, "sse: assembled OK");
		json_t *m =
		    json_object_get(json_array_get(json_object_get(resp, "choices"), 0), "message");
		CHECK(!strcmp(json_get_str(m, "role") ?: "", "assistant"), "sse: role");
		CHECK(!strcmp(json_get_str(m, "content") ?: "", "Hello"), "sse: content joined");
		json_t *tc0 = json_array_get(json_object_get(m, "tool_calls"), 0);
		CHECK(!strcmp(json_get_str(tc0, "id") ?: "", "call_9"), "sse: call id kept");
		const json_t *tfn = json_object_get(tc0, "function");
		CHECK(!strcmp(json_get_str(tfn, "name") ?: "", "bash"), "sse: name joined");
		CHECK(!strcmp(json_get_str(tfn, "arguments") ?: "", "{\"cmd\":\"ls\"}"),
		      "sse: arguments joined");
		json_decref(resp);
		http_sse_free(&h);
	}
	free(wire.p);

	/* A stream cut before finish_reason is retryable. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *cut = "HTTP/1.1 200 OK\r\n\r\n"
				  "data: {\"choices\":[{\"delta\":{\"content\":\"He\"}}]}\n"
				  "data: {\"choices\":[{\"delta\":{\"content";
		sse_feed_pieces(&h, cut, 5);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strcmp(eb, "decode: stream ended without finish_reason"),
		      "sse: truncated stream is retryable");
		http_sse_free(&h);
	}
	/* [DONE] without finish_reason is incomplete and retryable. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *nofin = "HTTP/1.1 200 OK\r\n\r\n"
				    "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n"
				    "data: [DONE]\n";
		sse_feed_pieces(&h, nofin, 3);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strcmp(eb, "decode: stream ended without finish_reason"),
		      "sse: [DONE] without finish is retryable");
		http_sse_free(&h);
	}
	/* Malformed event JSON is retryable. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *bad = "HTTP/1.1 200 OK\r\n\r\ndata: {broken\n";
		sse_feed_pieces(&h, bad, 4);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strncmp(eb, "decode: ", 8),
		      "sse: malformed payload is retryable");
		http_sse_free(&h);
	}
	/* HTTP 500 around a stream attempt is retryable. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *boom = "HTTP/1.1 500 Oops\r\n\r\nserver on fire";
		sse_feed_pieces(&h, boom, 6);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strncmp(eb, "http 500: ", 10),
		      "sse: http 5xx is retryable");
		http_sse_free(&h);
	}
	/* A non-retryable status with an unparseable body fails outright; a
	 * JSON error body is judged by its code. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *denied = "HTTP/1.1 401 Unauthorized\r\n\r\n<html>nope</html>";
		sse_feed_pieces(&h, denied, 8);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_FAIL &&
			  !strncmp(eb, "http 401: ", 10),
		      "sse: http 401 with non-JSON body is fatal");
		http_sse_free(&h);
	}
	{
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(classify_body(400, "{\"error\":{\"code\":429,\"message\":\"slow\"}}", &resp,
				    eb, sizeof eb) == REQ_RETRY &&
			  !strcmp(eb, "api 429: slow"),
		      "classify: body-level 429 retries");
		CHECK(classify_body(200, "{\"error\":{\"code\":\"invalid\",\"message\":\"m\"}}",
				    &resp, eb, sizeof eb) == REQ_FAIL &&
			  !strcmp(eb, "api invalid: m"),
		      "classify: textual non-429 code is fatal");
		CHECK(classify_body(200, "{\"choices\":", &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strncmp(eb, "decode: ", 8),
		      "classify: cut 200 body retries");
		CHECK(classify_body(503, "busy", &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strcmp(eb, "http 503: busy"),
		      "classify: 5xx retries");
		CHECK(classify_body(200, "{\"choices\":[]}", &resp, eb, sizeof eb) == REQ_OK &&
			  resp,
		      "classify: plain body handed back");
		json_decref(resp);
	}
	/* A tool_calls index outside the sane range is a malformed stream. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *neg =
		    "HTTP/1.1 200 OK\r\n\r\n"
		    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":-1,"
		    "\"function\":{\"name\":\"x\"}}]}}]}\n"
		    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n";
		sse_feed_pieces(&h, neg, 9);
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_RETRY &&
			  strstr(eb, "index -1 out of range"),
		      "sse: negative tool_calls index is retryable");
		CHECK(acc.ncalls == 0, "sse: no slots allocated for a bad index");
		http_sse_free(&h);
	}
	/* No-progress guard: keepalives past the idle window abort the stream;
	 * a state-advancing event inside the window keeps it alive. */
	{
		SseAccum acc = {0};
		HttpSse h = {0};
		h.acc = &acc;
		const char *hdr = "HTTP/1.1 200 OK\r\n\r\n";
		CHECK(http_sse_feed(&h, hdr, strlen(hdr)), "stall: headers alone are fine");
		h.last_progress = mono_now() - SSE_IDLE_SECONDS - 1;
		const char *delta = "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n";
		CHECK(http_sse_feed(&h, delta, strlen(delta)), "stall: a delta resets the window");
		CHECK(mono_now() - h.last_progress < 1, "stall: progress timestamp advanced");
		h.last_progress = mono_now() - SSE_IDLE_SECONDS - 1;
		CHECK(!http_sse_feed(&h, ": keepalive\n", 12),
		      "stall: keepalive past window aborts");
		json_t *resp = NULL;
		char eb[256] = "";
		CHECK(sse_result(&h, &resp, eb, sizeof eb) == REQ_RETRY &&
			  !strcmp(eb, "decode: stream stalled"),
		      "stall: reported as a retryable decode failure");
		http_sse_free(&h);
	}

	/* Backoff: full jitter stays within [base/2, base], base = min(2^n, 30). */
	CHECK(backoff_seconds(0, 0.0) == 0.5 && backoff_seconds(0, 0.999) < 1.0,
	      "backoff: attempt 0 within [0.5, 1)");
	CHECK(backoff_seconds(3, 0.5) == 6.0, "backoff: attempt 3 midpoint is 6s");
	CHECK(backoff_seconds(5, 0.0) == 15.0 && backoff_seconds(9, 0.999) < 30.0,
	      "backoff: capped at 30s from attempt 5 on");
	for (int i = 0; i < 100; i++) {
		double u = rand_unit();
		CHECK(u >= 0.0 && u < 1.0, "backoff: rand_unit in [0, 1)");
	}

	/* Endpoint parsing: scheme picks TLS and the default port, an explicit
	 * port wins, the path defaults to "/". */
	endpoint_parse("http://127.0.0.1:2345");
	CHECK(!g_tls && !strcmp(g_port, "2345") && !strcmp(g_host, "127.0.0.1") &&
		  !strcmp(g_hosthdr, "127.0.0.1:2345") && !strcmp(g_path, "/"),
	      "endpoint: plain http with port");
	endpoint_parse("https://api.example.com/v1/chat/completions");
	CHECK(g_tls && !strcmp(g_port, "443") && !strcmp(g_host, "api.example.com") &&
		  !strcmp(g_hosthdr, "api.example.com") && !strcmp(g_path, "/v1/chat/completions"),
	      "endpoint: https with path");

	/* Truncation backs off to a UTF-8 boundary and tags the cut. */
	char *cut = str_trunc("ab\xc3\xa9z", 3, "truncated"); /* cap lands inside e-acute */
	CHECK(!strcmp(cut, "ab...[truncated]"), "trunc: never splits a multibyte sequence");
	free(cut);
	cut = str_trunc("abc", 3, "truncated");
	CHECK(!strcmp(cut, "abc"), "trunc: exact fit untouched");
	free(cut);

	/* bash: exit status is reported in-band; argument validation messages. */
	r = tool_dispatch(d, "bash", "{\"cmd\":\"echo out; echo err >&2; exit 7\"}");
	CHECK(!strncmp(r, "exit error: exit status 7\n", 26) && strstr(r, "out") &&
		  strstr(r, "err"),
	      "bash: nonzero exit reported with combined output");
	free(r);
	r = tool_dispatch(d, "bash", "{\"cmd\":\"cat\"}"); /* stdin is /dev/null: must not hang */
	CHECK(!strcmp(r, ""), "bash: commands read an empty stdin");
	free(r);
	r = tool_dispatch(d, "bash", "{}");
	CHECK(!strcmp(r, "error: missing argument for bash (cmd)"), "dispatch: missing cmd");
	free(r);
	r = tool_dispatch(d, "write", "{\"path\":\"x\"}");
	CHECK(!strcmp(r, "error: missing argument for write (content)"),
	      "dispatch: missing content");
	free(r);
	r = tool_dispatch(d, "read", "[1,2]");
	CHECK(!strcmp(r, "bad arguments: not a JSON object"), "dispatch: non-object arguments");
	free(r);
	r = tool_dispatch(d, "read", "{\"path\":");
	CHECK(!strncmp(r, "bad arguments: ", 15), "dispatch: malformed arguments");
	free(r);
	r = tool_dispatch(d, "nope", "{}");
	CHECK(!strcmp(r, "unknown tool nope"), "dispatch: unknown tool");
	free(r);

	/* The advertised tools are canonically equal to the frozen spec. */
	json_t *spec = json_load_file("../spec/tools.json", 0, NULL);
	if (spec) {
		json_t *tools = tools_build();
		char *want = t_canon(spec), *got = t_canon(tools);
		CHECK(!strcmp(want, got), "tools: canonical equality with spec/tools.json");
		free(want);
		free(got);
		json_decref(tools);
		json_decref(spec);
	} else {
		fprintf(stderr, "skip: ../spec/tools.json not found (run from bench/agent-c)\n");
	}

	printf(fails ? "FAIL (%d)\n" : "PASS (all offline tests)\n", fails);
	return fails != 0;
}
#endif
