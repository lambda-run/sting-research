const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const transport_mod = @import("transport.zig");
const Transport = transport_mod.Transport;

const system_prompt =
    "You are a coding agent. Use the tools to inspect and edit files in the working " ++
    "directory. When the task is done, reply with a short summary and no tool call.";

const tools_json =
    "[{\"type\":\"function\",\"function\":{" ++
    "\"name\":\"bash\",\"description\":\"Run a shell command in the working directory.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{" ++
    "\"cmd\":{\"type\":\"string\",\"description\":\"the command\"}},\"required\":[\"cmd\"]}}}," ++
    "{\"type\":\"function\",\"function\":{" ++
    "\"name\":\"read\",\"description\":\"Read a file.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{" ++
    "\"path\":{\"type\":\"string\",\"description\":\"relative path\"}},\"required\":[\"path\"]}}}," ++
    "{\"type\":\"function\",\"function\":{" ++
    "\"name\":\"write\",\"description\":\"Write a file, replacing it entirely.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{" ++
    "\"path\":{\"type\":\"string\",\"description\":\"relative path\"}," ++
    "\"content\":{\"type\":\"string\",\"description\":\"full contents\"}}," ++
    "\"required\":[\"path\",\"content\"]}}}," ++
    "{\"type\":\"function\",\"function\":{" ++
    "\"name\":\"edit\",\"description\":\"Replace an exact string in a file. The old string must appear exactly once.\"," ++
    "\"parameters\":{\"type\":\"object\",\"properties\":{" ++
    "\"path\":{\"type\":\"string\",\"description\":\"relative path\"}," ++
    "\"old_string\":{\"type\":\"string\",\"description\":\"exact text to replace\"}," ++
    "\"new_string\":{\"type\":\"string\",\"description\":\"replacement text\"}}," ++
    "\"required\":[\"path\",\"old_string\",\"new_string\"]}}}]";

const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
};

const Answer = struct {
    content: []const u8,
    calls: []const ToolCall,
};

const Message = struct {
    role: []const u8,
    content: []const u8 = "",
    calls: []const ToolCall = &.{},
    tool_call_id: []const u8 = "",
    owned: bool = false,
};

const CallAccumulator = struct {
    id: []const u8 = "",
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
};

const Response = struct {
    allocator: Allocator,
    header: std.ArrayList(u8) = .empty,
    line: std.ArrayList(u8) = .empty,
    chunk_size: std.ArrayList(u8) = .empty,
    content: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(CallAccumulator) = .empty,
    status: u16 = 0,
    headers_done: bool = false,
    chunked: bool = false,
    chunk_state: enum { size, data, data_crlf, trailers } = .size,
    chunk_remaining: usize = 0,
    done: bool = false,
    failed: bool = false,
    error_body: std.ArrayList(u8) = .empty,

    fn deinit(self: *Response) void {
        self.header.deinit(self.allocator);
        self.line.deinit(self.allocator);
        self.chunk_size.deinit(self.allocator);
        self.content.deinit(self.allocator);
        self.error_body.deinit(self.allocator);
        for (self.calls.items) |*call| {
            call.name.deinit(self.allocator);
            call.arguments.deinit(self.allocator);
            if (call.id.len > 0) self.allocator.free(call.id);
        }
        self.calls.deinit(self.allocator);
    }

    fn sink(context: *anyopaque, bytes: []const u8) void {
        const self: *Response = @ptrCast(@alignCast(context));
        self.feed(bytes) catch {
            self.failed = true;
        };
    }

    fn feed(self: *Response, bytes: []const u8) !void {
        if (self.failed) return;
        // H1 contributes its wire headers and chunk framing; H2 contributes a
        // synthetic status line followed by already-decoded DATA frames.
        if (self.headers_done) return self.feedTransfer(bytes);
        try self.header.appendSlice(self.allocator, bytes);
        if (self.header.items.len > 65536) return error.HeadersTooLarge;
        const split = std.mem.indexOf(u8, self.header.items, "\r\n\r\n") orelse return;
        const first_line_end = std.mem.indexOf(u8, self.header.items[0..split], "\r\n") orelse split;
        var words = std.mem.tokenizeScalar(u8, self.header.items[0..first_line_end], ' ');
        _ = words.next();
        self.status = std.fmt.parseUnsigned(u16, words.next() orelse "0", 10) catch 0;
        self.chunked = containsIgnoreCase(self.header.items[0..split], "transfer-encoding: chunked");
        self.headers_done = true;
        const body_start = split + 4;
        if (body_start < self.header.items.len)
            try self.feedTransfer(self.header.items[body_start..]);
        self.header.clearRetainingCapacity();
    }

    fn feedTransfer(self: *Response, bytes: []const u8) !void {
        if (!self.chunked) return self.feedBody(bytes);
        var offset: usize = 0;
        while (offset < bytes.len) {
            switch (self.chunk_state) {
                .size => {
                    const byte = bytes[offset];
                    offset += 1;
                    if (byte != '\n') {
                        if (byte != '\r') try self.chunk_size.append(self.allocator, byte);
                        continue;
                    }
                    const semicolon = std.mem.indexOfScalar(u8, self.chunk_size.items, ';') orelse self.chunk_size.items.len;
                    self.chunk_remaining = std.fmt.parseUnsigned(usize, self.chunk_size.items[0..semicolon], 16) catch return error.BadChunk;
                    self.chunk_size.clearRetainingCapacity();
                    self.chunk_state = if (self.chunk_remaining == 0) .trailers else .data;
                },
                .data => {
                    const take = @min(bytes.len - offset, self.chunk_remaining);
                    try self.feedBody(bytes[offset..][0..take]);
                    offset += take;
                    self.chunk_remaining -= take;
                    if (self.chunk_remaining == 0) self.chunk_state = .data_crlf;
                },
                .data_crlf => {
                    if (bytes[offset] == '\n') self.chunk_state = .size;
                    offset += 1;
                },
                .trailers => return,
            }
        }
    }

    fn feedBody(self: *Response, bytes: []const u8) !void {
        if (self.status != 200) {
            try self.error_body.appendSlice(self.allocator, bytes);
            return;
        }
        for (bytes) |byte| {
            if (byte != '\n') {
                try self.line.append(self.allocator, byte);
                continue;
            }
            if (self.line.items.len > 0 and self.line.items[self.line.items.len - 1] == '\r')
                _ = self.line.pop();
            try self.consumeLine(self.line.items);
            self.line.clearRetainingCapacity();
        }
    }

    fn consumeLine(self: *Response, line: []const u8) !void {
        if (!std.mem.startsWith(u8, line, "data:")) return;
        const payload = std.mem.trimStart(u8, line[5..], " ");
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.done = true;
            return;
        }
        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, payload, .{}) catch
            return error.BadSseJson;
        defer parsed.deinit();
        const root = parsed.value;
        if (field(root, "error") != null) return error.ApiError;
        const choices = field(root, "choices") orelse return;
        const choice = switch (choices) {
            .array => |array| if (array.items.len > 0) array.items[0] else return,
            else => return,
        };
        const delta = field(choice, "delta") orelse return;
        if (stringField(delta, "content")) |text|
            try self.content.appendSlice(self.allocator, text);
        const tool_calls = field(delta, "tool_calls") orelse return;
        switch (tool_calls) {
            .array => |array| for (array.items) |call_delta| try self.mergeCall(call_delta),
            else => {},
        }
    }

    fn mergeCall(self: *Response, delta: std.json.Value) !void {
        const index_value = field(delta, "index") orelse return;
        const index: usize = switch (index_value) {
            .integer => |number| if (number >= 0) @intCast(number) else return,
            else => return,
        };
        while (self.calls.items.len <= index)
            try self.calls.append(self.allocator, .{});
        const call = &self.calls.items[index];
        if (stringField(delta, "id")) |id| {
            if (call.id.len > 0) self.allocator.free(call.id);
            call.id = try self.allocator.dupe(u8, id);
        }
        const function_value = field(delta, "function") orelse return;
        if (stringField(function_value, "name")) |name|
            try call.name.appendSlice(self.allocator, name);
        if (stringField(function_value, "arguments")) |arguments|
            try call.arguments.appendSlice(self.allocator, arguments);
    }

    fn finish(self: *Response) !Answer {
        if (self.failed or !self.headers_done) return error.InvalidResponse;
        if (self.status != 200) {
            std.debug.print("api {d}: {s}\n", .{ self.status, self.error_body.items });
            return if (self.status == 429 or self.status >= 500) error.RetryableResponse else error.ApiError;
        }
        if (!self.done) return error.IncompleteSse;
        const calls = try self.allocator.alloc(ToolCall, self.calls.items.len);
        for (self.calls.items, calls) |source, *destination| {
            if (source.id.len == 0 or source.name.items.len == 0) return error.InvalidToolCall;
            destination.* = .{
                .id = try self.allocator.dupe(u8, source.id),
                .name = try self.allocator.dupe(u8, source.name.items),
                .arguments = try self.allocator.dupe(u8, source.arguments.items),
            };
        }
        return .{
            .content = try self.allocator.dupe(u8, self.content.items),
            .calls = calls,
        };
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[index..][0..needle.len], needle)) return true;
    }
    return false;
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return switch (value) {
        .object => |object| object.get(name),
        else => null,
    };
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const candidate = field(value, name) orelse return null;
    return switch (candidate) {
        .string => |text| text,
        else => null,
    };
}

fn buildRequest(allocator: Allocator, model: []const u8, reasoning: []const u8, messages: []const Message) ![:0]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    var json = std.json.Stringify{ .writer = &output.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("model");
    try json.write(model);
    try json.objectField("messages");
    try json.beginArray();
    for (messages) |message| {
        try json.beginObject();
        try json.objectField("role");
        try json.write(message.role);
        if (message.content.len > 0 or std.mem.eql(u8, message.role, "tool")) {
            try json.objectField("content");
            try json.write(message.content);
        }
        if (message.calls.len > 0) {
            try json.objectField("tool_calls");
            try json.beginArray();
            for (message.calls) |call| {
                try json.beginObject();
                try json.objectField("id");
                try json.write(call.id);
                try json.objectField("type");
                try json.write("function");
                try json.objectField("function");
                try json.beginObject();
                try json.objectField("name");
                try json.write(call.name);
                try json.objectField("arguments");
                try json.write(call.arguments);
                try json.endObject();
                try json.endObject();
            }
            try json.endArray();
        }
        if (message.tool_call_id.len > 0) {
            try json.objectField("tool_call_id");
            try json.write(message.tool_call_id);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("tools");
    try json.beginWriteRaw();
    try json.writer.writeAll(tools_json);
    json.endWriteRaw();
    if (reasoning.len > 0) {
        try json.objectField("reasoning_effort");
        try json.write(reasoning);
    }
    try json.objectField("stream");
    try json.write(true);
    try json.endObject();
    return output.toOwnedSliceSentinel(0);
}

fn historyBytes(messages: []const Message) usize {
    var total: usize = 0;
    for (messages) |message| {
        total += message.content.len;
        for (message.calls) |call| total += call.name.len + call.arguments.len;
    }
    return total;
}

fn freeMessage(allocator: Allocator, message: Message) void {
    if (!message.owned) return;
    allocator.free(message.content);
    for (message.calls) |call| {
        allocator.free(call.id);
        allocator.free(call.name);
        allocator.free(call.arguments);
    }
    if (message.calls.len > 0) allocator.free(message.calls);
}

fn compactHistory(allocator: Allocator, messages: *std.ArrayList(Message)) !void {
    const protected_start = messages.items.len -| 6;
    for (messages.items[0..protected_start]) |*message| {
        if (std.mem.eql(u8, message.role, "tool") and message.content.len > 500) {
            const replacement = try std.mem.concat(
                allocator,
                u8,
                &.{ message.content[0..500], "...[compacted]" },
            );
            if (message.owned) allocator.free(message.content);
            message.content = replacement;
            message.owned = true;
        }
        for (@constCast(message.calls)) |*call| {
            if (call.arguments.len <= 500) continue;
            const replacement = try std.mem.concat(
                allocator,
                u8,
                &.{ call.arguments[0..500], "...[compacted]" },
            );
            allocator.free(call.arguments);
            call.arguments = replacement;
        }
    }
    if (historyBytes(messages.items) <= 120000) return;

    var index: usize = 2;
    const has_marker = messages.items.len > index and
        std.mem.eql(u8, messages.items[index].content, "[compacted: earlier turns removed]");
    if (has_marker) index += 1;
    var dropped = false;
    while (historyBytes(messages.items) > 120000 and index < messages.items.len -| 6 and
        std.mem.eql(u8, messages.items[index].role, "assistant"))
    {
        var end = index + 1;
        while (end < messages.items.len and std.mem.eql(u8, messages.items[end].role, "tool"))
            end += 1;
        if (end > messages.items.len -| 6) break;
        var remaining = end - index;
        while (remaining > 0) : (remaining -= 1)
            freeMessage(allocator, messages.orderedRemove(index));
        dropped = true;
    }
    if (dropped and !has_marker) {
        try messages.insert(allocator, index, .{
            .role = "user",
            .content = "[compacted: earlier turns removed]",
        });
    }
}

fn safePath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part|
        if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn argument(value: std.json.Value, name: []const u8) ![]const u8 {
    return stringField(value, name) orelse error.MissingArgument;
}

fn capped(allocator: Allocator, text: []const u8) ![]const u8 {
    if (text.len <= 30000) return allocator.dupe(u8, text);
    return std.mem.concat(allocator, u8, &.{ text[0..30000], "...[truncated]" });
}

fn runTool(allocator: Allocator, io: Io, call: ToolCall) ![]const u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, call.arguments, .{}) catch
        return allocator.dupe(u8, "invalid tool arguments");
    defer parsed.deinit();
    const args = parsed.value;
    if (std.mem.eql(u8, call.name, "bash")) {
        const command = try argument(args, "cmd");
        const result = std.process.run(allocator, io, .{
            .argv = &.{ "/bin/sh", "-c", command },
            // Keep collection bounded, then apply the smaller model-facing
            // cap below so truncation carries the canonical suffix.
            .stdout_limit = .limited(300000),
            .stderr_limit = .limited(300000),
        }) catch |err| return std.fmt.allocPrint(allocator, "error: bash: {s}", .{@errorName(err)});
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        switch (result.term) {
            .exited => |code| if (code != 0) try output.writer.print("exit {d}\n", .{code}),
            .signal => |signal| try output.writer.print("signal {d}\n", .{@intFromEnum(signal)}),
            .stopped => |signal| try output.writer.print("stopped {d}\n", .{@intFromEnum(signal)}),
            .unknown => |code| try output.writer.print("status {d}\n", .{code}),
        }
        try output.writer.writeAll(result.stdout);
        try output.writer.writeAll(result.stderr);
        const raw = try output.toOwnedSlice();
        defer allocator.free(raw);
        return capped(allocator, raw);
    }
    const path = try argument(args, "path");
    if (!safePath(path)) return allocator.dupe(u8, "error: path must stay inside the working directory");
    if (std.mem.eql(u8, call.name, "read")) {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err|
            return std.fmt.allocPrint(allocator, "error: read: {s}", .{@errorName(err)});
        defer allocator.free(data);
        return capped(allocator, data);
    }
    if (std.mem.eql(u8, call.name, "write")) {
        const content = try argument(args, "content");
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content }) catch |err|
            return std.fmt.allocPrint(allocator, "write: {s}", .{@errorName(err)});
        return std.fmt.allocPrint(allocator, "wrote {s}", .{path});
    }
    if (std.mem.eql(u8, call.name, "edit")) {
        const old = try argument(args, "old_string");
        const new = try argument(args, "new_string");
        if (old.len == 0) return allocator.dupe(u8, "edit: old_string must not be empty");
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err|
            return std.fmt.allocPrint(allocator, "edit: {s}", .{@errorName(err)});
        defer allocator.free(data);
        const first = std.mem.indexOf(u8, data, old) orelse
            return allocator.dupe(u8, "edit: old_string not found");
        if (std.mem.indexOfPos(u8, data, first + old.len, old) != null)
            return allocator.dupe(u8, "edit: old_string is not unique");
        const replacement = try std.mem.concat(allocator, u8, &.{ data[0..first], new, data[first + old.len ..] });
        defer allocator.free(replacement);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = replacement }) catch |err|
            return std.fmt.allocPrint(allocator, "edit: {s}", .{@errorName(err)});
        return std.fmt.allocPrint(allocator, "edited {s}", .{path});
    }
    return std.fmt.allocPrint(allocator, "unknown tool: {s}", .{call.name});
}

pub const Options = struct {
    url: []const u8,
    key: []const u8,
    model: []const u8,
    reasoning: []const u8,
    prompt: []const u8,
    prefer_h2: bool,
    trace_http: bool,
};

pub fn run(allocator: Allocator, io: Io, options: Options, stdout: *std.Io.Writer) !void {
    var connection = try Transport.init(allocator, options.url, options.prefer_h2, options.trace_http);
    defer connection.deinit();
    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |message| freeMessage(allocator, message);
        messages.deinit(allocator);
    }
    try messages.append(allocator, .{ .role = "system", .content = system_prompt });
    try messages.append(allocator, .{ .role = "user", .content = options.prompt });

    var turn: usize = 0;
    while (turn < 20) : (turn += 1) {
        try compactHistory(allocator, &messages);
        const request = try buildRequest(allocator, options.model, options.reasoning, messages.items);
        defer allocator.free(request);
        var attempt: usize = 0;
        var completed: ?Answer = null;
        while (attempt < 4 and completed == null) : (attempt += 1) {
            var response = Response{ .allocator = allocator };
            defer response.deinit();
            connection.post(allocator, options.key, request, .{
                .context = &response,
                .write_fn = Response.sink,
            }) catch |err| {
                if (err == error.PartialResponse) return err;
                if (attempt == 3) return err;
                try std.Io.sleep(io, .fromMilliseconds(@intCast(200 * (attempt + 1))), .awake);
                continue;
            };
            completed = response.finish() catch |err| switch (err) {
                error.RetryableResponse, error.IncompleteSse, error.InvalidResponse => {
                    if (attempt == 3) return err;
                    try std.Io.sleep(io, .fromMilliseconds(@intCast(200 * (attempt + 1))), .awake);
                    continue;
                },
                else => return err,
            };
        }
        const answer = completed orelse return error.RequestFailed;
        try messages.append(allocator, .{
            .role = "assistant",
            .content = answer.content,
            .calls = answer.calls,
            .owned = true,
        });
        if (answer.calls.len == 0) {
            try stdout.print("{s}\n", .{answer.content});
            try stdout.flush();
            return;
        }
        for (answer.calls) |call| {
            const result = runTool(allocator, io, call) catch |err|
                try std.fmt.allocPrint(allocator, "tool: {s}", .{@errorName(err)});
            try messages.append(allocator, .{
                .role = "tool",
                .content = result,
                .tool_call_id = call.id,
                .owned = true,
            });
        }
    }
    return error.TurnLimit;
}
