const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @cImport({
    @cInclude("netdb.h");
    @cInclude("nghttp2/nghttp2.h");
    @cInclude("openssl/ssl.h");
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
});

/// Receiver for response bytes. `write_fn` returns false to abandon the
/// response early; the transport then reports `error.PartialResponse`.
pub const Sink = struct {
    context: *anyopaque,
    write_fn: *const fn (*anyopaque, []const u8) bool,

    fn write(self: Sink, bytes: []const u8) bool {
        return self.write_fn(self.context, bytes);
    }
};

const H2Request = struct {
    body: []const u8,
    body_offset: usize = 0,
    sink: Sink,
    status: c_int = 0,
    emitted: bool = false,
    abandoned: bool = false,
    done: bool = false,
    error_code: u32 = 0,

    fn emitStatus(self: *H2Request) void {
        if (self.emitted or self.status == 0) return;
        var buffer: [48]u8 = undefined;
        const header = std.fmt.bufPrint(&buffer, "HTTP/2 {d}\r\n\r\n", .{self.status}) catch return;
        self.emitted = true;
        self.deliver(header);
    }

    fn deliver(self: *H2Request, bytes: []const u8) void {
        if (self.abandoned or self.sink.write(bytes)) return;
        self.abandoned = true;
        self.done = true;
    }
};

pub const Transport = struct {
    allocator: Allocator,
    host: [:0]u8,
    port: [:0]u8,
    authority: [:0]u8,
    path: [:0]u8,
    tls: bool,
    prefer_h2: bool,
    trace: bool,
    fd: c_int = -1,
    ssl_context: ?*c.SSL_CTX = null,
    h2_ssl: ?*c.SSL = null,
    h2_session: ?*c.nghttp2_session = null,

    pub fn init(allocator: Allocator, url: []const u8, prefer_h2: bool, trace: bool) !Transport {
        var rest = url;
        var tls = false;
        var default_port: []const u8 = undefined;
        if (std.mem.startsWith(u8, rest, "https://")) {
            tls = true;
            rest = rest[8..];
            default_port = "443";
        } else if (std.mem.startsWith(u8, rest, "http://")) {
            rest = rest[7..];
            default_port = "80";
        } else return error.InvalidUrl;

        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const authority_text = rest[0..slash];
        if (authority_text.len == 0) return error.InvalidUrl;
        const path_text = if (slash < rest.len) rest[slash..] else "/";
        var host_text = authority_text;
        var port_text = default_port;
        if (authority_text[0] == '[') {
            const bracket = std.mem.indexOfScalar(u8, authority_text, ']') orelse return error.InvalidUrl;
            host_text = authority_text[1..bracket];
            if (bracket + 1 < authority_text.len) {
                if (authority_text[bracket + 1] != ':') return error.InvalidUrl;
                port_text = authority_text[bracket + 2 ..];
            }
        } else if (std.mem.count(u8, authority_text, ":") == 1) {
            const colon = std.mem.indexOfScalar(u8, authority_text, ':').?;
            host_text = authority_text[0..colon];
            port_text = authority_text[colon + 1 ..];
        }
        if (host_text.len == 0 or port_text.len == 0) return error.InvalidUrl;

        const host = try allocator.dupeZ(u8, host_text);
        errdefer allocator.free(host);
        const port = try allocator.dupeZ(u8, port_text);
        errdefer allocator.free(port);
        const authority = try allocator.dupeZ(u8, authority_text);
        errdefer allocator.free(authority);
        const path = try allocator.dupeZ(u8, path_text);
        errdefer allocator.free(path);
        var result = Transport{
            .allocator = allocator,
            .host = host,
            .port = port,
            .authority = authority,
            .path = path,
            .tls = tls,
            .prefer_h2 = prefer_h2 and tls,
            .trace = trace,
        };
        errdefer result.deinit();
        if (tls) {
            result.ssl_context = c.SSL_CTX_new(c.TLS_client_method()) orelse return error.TlsInit;
            if (c.SSL_CTX_set_default_verify_paths(result.ssl_context) != 1) return error.TlsInit;
            c.SSL_CTX_set_verify(result.ssl_context, c.SSL_VERIFY_PEER, null);
        }
        return result;
    }

    pub fn deinit(self: *Transport) void {
        self.closeH2();
        if (self.ssl_context) |context| c.SSL_CTX_free(context);
        self.allocator.free(self.host);
        self.allocator.free(self.port);
        self.allocator.free(self.authority);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    fn closeH2(self: *Transport) void {
        if (self.h2_session) |session| c.nghttp2_session_del(session);
        if (self.h2_ssl) |ssl| c.SSL_free(ssl);
        if (self.fd >= 0) _ = c.close(self.fd);
        self.h2_session = null;
        self.h2_ssl = null;
        self.fd = -1;
    }

    fn tcpConnect(self: *Transport) !c_int {
        var hints: c.struct_addrinfo = std.mem.zeroes(c.struct_addrinfo);
        hints.ai_socktype = c.SOCK_STREAM;
        var addresses: ?*c.struct_addrinfo = null;
        if (c.getaddrinfo(self.host.ptr, self.port.ptr, &hints, &addresses) != 0)
            return error.ResolveFailed;
        defer c.freeaddrinfo(addresses);
        var current = addresses;
        while (current) |address| : (current = address.ai_next) {
            const fd = c.socket(address.ai_family, address.ai_socktype, address.ai_protocol);
            if (fd < 0) continue;
            const timeout = c.struct_timeval{ .tv_sec = 180, .tv_usec = 0 };
            _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &timeout, @sizeOf(@TypeOf(timeout)));
            _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDTIMEO, &timeout, @sizeOf(@TypeOf(timeout)));
            if (c.connect(fd, address.ai_addr, address.ai_addrlen) == 0) return fd;
            _ = c.close(fd);
        }
        return error.ConnectFailed;
    }

    fn h2Send(_: ?*c.nghttp2_session, data: [*c]const u8, length: usize, _: c_int, user_data: ?*anyopaque) callconv(.c) isize {
        const self: *Transport = @ptrCast(@alignCast(user_data.?));
        const n = c.SSL_write(self.h2_ssl.?, data, @intCast(length));
        if (n > 0) return n;
        const ssl_error = c.SSL_get_error(self.h2_ssl.?, n);
        return if (ssl_error == c.SSL_ERROR_WANT_READ or ssl_error == c.SSL_ERROR_WANT_WRITE)
            c.NGHTTP2_ERR_WOULDBLOCK
        else
            c.NGHTTP2_ERR_CALLBACK_FAILURE;
    }

    fn h2Header(session: ?*c.nghttp2_session, frame: [*c]const c.nghttp2_frame, name: [*c]const u8, name_len: usize, value: [*c]const u8, value_len: usize, _: u8, _: ?*anyopaque) callconv(.c) c_int {
        if (frame.*.hd.type != c.NGHTTP2_HEADERS or name_len != 7 or
            !std.mem.eql(u8, name[0..name_len], ":status")) return 0;
        const stream_data = c.nghttp2_session_get_stream_user_data(session, frame.*.hd.stream_id) orelse return 0;
        const request: *H2Request = @ptrCast(@alignCast(stream_data));
        request.status = std.fmt.parseInt(c_int, value[0..value_len], 10) catch 0;
        return 0;
    }

    fn h2Data(session: ?*c.nghttp2_session, _: u8, stream_id: i32, data: [*c]const u8, length: usize, _: ?*anyopaque) callconv(.c) c_int {
        const stream_data = c.nghttp2_session_get_stream_user_data(session, stream_id) orelse return 0;
        const request: *H2Request = @ptrCast(@alignCast(stream_data));
        request.emitStatus();
        request.deliver(data[0..length]);
        return 0;
    }

    fn h2StreamClose(session: ?*c.nghttp2_session, stream_id: i32, error_code: u32, _: ?*anyopaque) callconv(.c) c_int {
        const stream_data = c.nghttp2_session_get_stream_user_data(session, stream_id) orelse return 0;
        const request: *H2Request = @ptrCast(@alignCast(stream_data));
        request.emitStatus();
        request.error_code = error_code;
        request.done = true;
        return 0;
    }

    fn h2BodyRead(_: ?*c.nghttp2_session, _: i32, buffer: [*c]u8, length: usize, flags: [*c]u32, source: [*c]c.nghttp2_data_source, _: ?*anyopaque) callconv(.c) isize {
        const request: *H2Request = @ptrCast(@alignCast(source.*.ptr.?));
        const remaining = request.body.len - request.body_offset;
        const take = @min(remaining, length);
        @memcpy(buffer[0..take], request.body[request.body_offset..][0..take]);
        request.body_offset += take;
        if (request.body_offset == request.body.len) flags.* |= c.NGHTTP2_DATA_FLAG_EOF;
        return @intCast(take);
    }

    fn connectH2(self: *Transport) !void {
        if (self.h2_session != null) return;
        self.fd = try self.tcpConnect();
        errdefer self.closeH2();
        self.h2_ssl = c.SSL_new(self.ssl_context.?) orelse return error.TlsInit;
        if (c.SSL_set_tlsext_host_name(self.h2_ssl.?, self.host.ptr) != 1 or
            c.SSL_set1_host(self.h2_ssl.?, self.host.ptr) != 1 or
            c.SSL_set_fd(self.h2_ssl.?, self.fd) != 1) return error.TlsInit;
        const alpn = [_]u8{ 2, 'h', '2' };
        if (c.SSL_set_alpn_protos(self.h2_ssl.?, &alpn, alpn.len) != 0) return error.TlsInit;
        if (c.SSL_connect(self.h2_ssl.?) != 1) return error.TlsConnect;
        var selected: [*c]const u8 = null;
        var selected_len: c_uint = 0;
        c.SSL_get0_alpn_selected(self.h2_ssl.?, &selected, &selected_len);
        if (selected_len != 2 or !std.mem.eql(u8, selected[0..2], "h2")) return error.NoH2;

        var callbacks: ?*c.nghttp2_session_callbacks = null;
        if (c.nghttp2_session_callbacks_new(&callbacks) != 0) return error.H2Init;
        defer c.nghttp2_session_callbacks_del(callbacks);
        c.nghttp2_session_callbacks_set_send_callback(callbacks, h2Send);
        c.nghttp2_session_callbacks_set_on_header_callback(callbacks, h2Header);
        c.nghttp2_session_callbacks_set_on_data_chunk_recv_callback(callbacks, h2Data);
        c.nghttp2_session_callbacks_set_on_stream_close_callback(callbacks, h2StreamClose);
        if (c.nghttp2_session_client_new(&self.h2_session, callbacks, self) != 0)
            return error.H2Init;
        if (c.nghttp2_submit_settings(self.h2_session, c.NGHTTP2_FLAG_NONE, null, 0) != 0 or
            c.nghttp2_session_send(self.h2_session) != 0) return error.H2Init;
        if (self.trace) std.debug.print("http: h2\n", .{});
    }

    fn header(name: [:0]const u8, value: [:0]const u8) c.nghttp2_nv {
        return .{
            .name = @ptrCast(@constCast(name.ptr)),
            .value = @ptrCast(@constCast(value.ptr)),
            .namelen = name.len,
            .valuelen = value.len,
            .flags = c.NGHTTP2_NV_FLAG_NONE,
        };
    }

    fn postH2(self: *Transport, allocator: Allocator, key: []const u8, body: []const u8, sink: Sink) !void {
        try self.connectH2();
        const authorization = try std.fmt.allocPrintSentinel(allocator, "Bearer {s}", .{key}, 0);
        defer allocator.free(authorization);
        const content_length = try std.fmt.allocPrintSentinel(allocator, "{d}", .{body.len}, 0);
        defer allocator.free(content_length);
        var headers = [_]c.nghttp2_nv{
            header(":method", "POST"),              header(":scheme", "https"),
            header(":authority", self.authority),   header(":path", self.path),
            header("authorization", authorization), header("content-type", "application/json"),
            header("accept", "text/event-stream"),  header("content-length", content_length),
        };
        var request = H2Request{ .body = body, .sink = sink };
        var provider = c.nghttp2_data_provider{
            .source = .{ .ptr = &request },
            .read_callback = h2BodyRead,
        };
        const stream_id = c.nghttp2_submit_request(self.h2_session, null, &headers, headers.len, &provider, &request);
        if (stream_id < 0 or c.nghttp2_session_send(self.h2_session) != 0) return error.H2Request;
        var wire: [16384]u8 = undefined;
        while (!request.done) {
            const n = c.SSL_read(self.h2_ssl.?, &wire, wire.len);
            if (n <= 0) return if (request.emitted) error.PartialResponse else error.H2Read;
            if (c.nghttp2_session_mem_recv(self.h2_session, &wire, @intCast(n)) < 0 or
                c.nghttp2_session_send(self.h2_session) != 0)
                return if (request.emitted) error.PartialResponse else error.H2Read;
        }
        // Once bytes reached the sink the attempt cannot fall back to HTTP/1.1:
        // the sink would see two responses spliced together.
        if (request.abandoned) return error.PartialResponse;
        if (request.error_code != c.NGHTTP2_NO_ERROR or request.status == 0)
            return if (request.emitted) error.PartialResponse else error.H2Request;
    }

    fn postH1(self: *Transport, allocator: Allocator, key: []const u8, body: []const u8, sink: Sink) !void {
        const request = try std.fmt.allocPrint(allocator, "POST {s} HTTP/1.1\r\nHost: {s}\r\nAuthorization: Bearer {s}\r\n" ++
            "Content-Type: application/json\r\nAccept: text/event-stream\r\n" ++
            "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ self.path, self.authority, key, body.len, body });
        defer allocator.free(request);
        const fd = try self.tcpConnect();
        defer _ = c.close(fd);
        if (!self.tls) {
            var offset: usize = 0;
            while (offset < request.len) {
                const n = c.write(fd, request.ptr + offset, request.len - offset);
                if (n <= 0) return error.WriteFailed;
                offset += @intCast(n);
            }
            var buffer: [16384]u8 = undefined;
            while (true) {
                const n = c.read(fd, &buffer, buffer.len);
                if (n < 0) return error.ReadFailed;
                if (n == 0) break;
                if (!sink.write(buffer[0..@intCast(n)])) return error.PartialResponse;
            }
            return;
        }

        const ssl = c.SSL_new(self.ssl_context.?) orelse return error.TlsInit;
        defer c.SSL_free(ssl);
        if (c.SSL_set_tlsext_host_name(ssl, self.host.ptr) != 1 or
            c.SSL_set1_host(ssl, self.host.ptr) != 1 or
            c.SSL_set_fd(ssl, fd) != 1) return error.TlsInit;
        if (c.SSL_connect(ssl) != 1) return error.TlsConnect;
        var offset: usize = 0;
        while (offset < request.len) {
            const n = c.SSL_write(ssl, request.ptr + offset, @intCast(request.len - offset));
            if (n <= 0) return error.WriteFailed;
            offset += @intCast(n);
        }
        var buffer: [16384]u8 = undefined;
        var received: usize = 0;
        while (true) {
            const n = c.SSL_read(ssl, &buffer, buffer.len);
            if (n <= 0) {
                if (received == 0 and c.SSL_get_error(ssl, n) != c.SSL_ERROR_ZERO_RETURN)
                    return error.ReadFailed;
                break;
            }
            received += @intCast(n);
            if (!sink.write(buffer[0..@intCast(n)])) return error.PartialResponse;
        }
    }

    /// Sends one request. HTTP/2 is tried first over TLS and, if it fails
    /// before any response byte was delivered, the request is resent over
    /// HTTP/1.1 and HTTP/2 is not tried again for this transport.
    pub fn post(self: *Transport, allocator: Allocator, key: []const u8, body: []const u8, sink: Sink) !void {
        if (self.prefer_h2) {
            self.postH2(allocator, key, body, sink) catch |err| {
                self.closeH2();
                if (err == error.PartialResponse) return err;
                self.prefer_h2 = false;
                if (self.trace) std.debug.print("http: http/1.1 fallback\n", .{});
                return self.postH1(allocator, key, body, sink);
            };
            return;
        }
        return self.postH1(allocator, key, body, sink);
    }
};

const testing = std.testing;

fn expectParsed(url: []const u8, host: []const u8, port: []const u8, path: []const u8, tls: bool) !void {
    var transport = try Transport.init(testing.allocator, url, true, false);
    defer transport.deinit();
    try testing.expectEqualStrings(host, transport.host);
    try testing.expectEqualStrings(port, transport.port);
    try testing.expectEqualStrings(path, transport.path);
    try testing.expectEqual(tls, transport.tls);
    try testing.expectEqual(tls, transport.prefer_h2);
}

test "Transport.init parses endpoint URLs and never negotiates h2 without TLS" {
    try expectParsed("http://127.0.0.1:20123", "127.0.0.1", "20123", "/", false);
    try expectParsed("http://127.0.0.1:20123/api/v1/chat/completions", "127.0.0.1", "20123", "/api/v1/chat/completions", false);
    try expectParsed("https://openrouter.ai/api/v1/chat/completions", "openrouter.ai", "443", "/api/v1/chat/completions", true);
    try expectParsed("http://[::1]:8080/x", "::1", "8080", "/x", false);
    try testing.expectError(error.InvalidUrl, Transport.init(testing.allocator, "ftp://x", true, false));
    try testing.expectError(error.InvalidUrl, Transport.init(testing.allocator, "http:///path", true, false));
    try testing.expectError(error.InvalidUrl, Transport.init(testing.allocator, "http://host:", true, false));
}
