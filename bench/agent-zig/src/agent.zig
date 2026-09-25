const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const transport_mod = @import("transport.zig");
const Transport = transport_mod.Transport;

// Contract constants (bench/UPGRADE.md §3, §7, §10, §12 and bench/spec/*).
/// Self-stop after this many requests, exiting nonzero.
const max_turns = 20;
/// Attempts per request; the final failure is fatal and never followed by a sleep.
const max_attempts = 4;
/// F5 step 2 folds old turn groups while the history measure exceeds this.
const budget = 120000;
/// F5 never touches the final messages of the history.
const protected_tail = 6;
/// F5 step 1 cuts old tool results and old tool-call arguments to this many bytes.
const compacted_bytes = 500;
const compacted_suffix = "...[compacted]";
const compaction_marker = "[compacted: earlier turns removed]";
/// Tool output attached to the history is cut at this many bytes.
const tool_output_bytes = 30000;
const truncated_suffix = "...[truncated]";
/// R7.5: abandon a response when no SSE data line advances state for this long.
const idle_limit: Io.Duration = .fromSeconds(180);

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
    calls: []ToolCall,
};

/// One history entry. `owned` marks content and calls as heap memory of this
/// message; the system prompt, the user prompt and the compaction marker are
/// static.
const Message = struct {
    role: []const u8,
    content: []const u8 = "",
    calls: []ToolCall = &.{},
    tool_call_id: []const u8 = "",
    owned: bool = false,
};

const CallAccumulator = struct {
    id: []const u8 = "",
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,
};

/// Incremental decoder for one streamed chat completion: HTTP/1.1 head and
/// chunk framing (HTTP/2 delivers a synthetic status line plus decoded DATA),
/// then SSE lines whose deltas accumulate into the non-streaming answer shape.
const Response = struct {
    allocator: Allocator,
    io: Io,
    last_progress: Io.Timestamp,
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

    fn init(allocator: Allocator, io: Io) Response {
        return .{ .allocator = allocator, .io = io, .last_progress = Io.Clock.awake.now(io) };
    }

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

    fn sink(self: *Response) transport_mod.Sink {
        return .{ .context = self, .write_fn = write };
    }

    /// Transport callback. Returns false once the response is undecodable or
    /// stalled so the transport stops reading and the attempt is retried.
    fn write(context: *anyopaque, bytes: []const u8) bool {
        const self: *Response = @ptrCast(@alignCast(context));
        self.feed(bytes) catch {
            self.failed = true;
        };
        return !self.failed and !self.stalled();
    }

    fn stalled(self: *const Response) bool {
        const idle = self.last_progress.durationTo(Io.Clock.awake.now(self.io));
        return idle.nanoseconds > idle_limit.nanoseconds;
    }

    fn feed(self: *Response, bytes: []const u8) !void {
        if (self.failed) return;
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

    /// One SSE line: comments and blank lines are skipped, `data:` payloads
    /// advance state (and the idle clock), `[DONE]` closes the stream.
    fn consumeLine(self: *Response, line: []const u8) !void {
        if (!std.mem.startsWith(u8, line, "data:")) return;
        self.last_progress = Io.Clock.awake.now(self.io);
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

    /// Classifies the finished response and hands the caller an owned answer.
    fn finish(self: *Response) !Answer {
        if (self.failed or !self.headers_done) return error.InvalidResponse;
        if (self.status != 200) {
            std.debug.print("api {d}: {s}\n", .{ self.status, self.error_body.items });
            return if (self.status == 429 or self.status >= 500) error.RetryableResponse else error.ApiError;
        }
        if (!self.done) return error.IncompleteSse;
        const calls = try self.allocator.alloc(ToolCall, self.calls.items.len);
        var built: usize = 0;
        errdefer {
            for (calls[0..built]) |call| freeCall(self.allocator, call);
            self.allocator.free(calls);
        }
        for (self.calls.items, calls) |source, *destination| {
            if (source.id.len == 0 or source.name.items.len == 0) return error.InvalidToolCall;
            const id = try self.allocator.dupe(u8, source.id);
            errdefer self.allocator.free(id);
            const name = try self.allocator.dupe(u8, source.name.items);
            errdefer self.allocator.free(name);
            const arguments = try self.allocator.dupe(u8, source.arguments.items);
            destination.* = .{ .id = id, .name = name, .arguments = arguments };
            built += 1;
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

/// Serializes the request body. Assistant messages without content omit the
/// field, which the conformance shape check treats the same as `null`.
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

/// F5 budget measure (R7.2): content bytes plus tool-call name and argument bytes.
fn historyBytes(messages: []const Message) usize {
    var total: usize = 0;
    for (messages) |message| {
        total += message.content.len;
        for (message.calls) |call| total += call.name.len + call.arguments.len;
    }
    return total;
}

fn freeCall(allocator: Allocator, call: ToolCall) void {
    allocator.free(call.id);
    allocator.free(call.name);
    allocator.free(call.arguments);
}

fn freeMessage(allocator: Allocator, message: Message) void {
    if (!message.owned) return;
    allocator.free(message.content);
    for (message.calls) |call| freeCall(allocator, call);
    if (message.calls.len > 0) allocator.free(message.calls);
}

/// F5 step 1 on one string: the first `compacted_bytes` plus the suffix, or
/// null when the text is short enough or already carries exactly that shape
/// (re-cutting it would allocate the same bytes again every turn).
fn compactText(allocator: Allocator, text: []const u8) !?[]u8 {
    if (text.len <= compacted_bytes) return null;
    if (text.len == compacted_bytes + compacted_suffix.len and std.mem.endsWith(u8, text, compacted_suffix))
        return null;
    return try std.mem.concat(allocator, u8, &.{ text[0..compacted_bytes], compacted_suffix });
}

/// F5 compaction, a pure function of the history (UPGRADE.md §3, §7, §10 R7.2).
/// Step 1 unconditionally cuts tool results and tool-call arguments older than
/// the protected tail. Step 2, only while still over budget, drops the oldest
/// (assistant, tool*) groups after the first user message and leaves a single
/// marker message in their place.
fn compactHistory(allocator: Allocator, messages: *std.ArrayList(Message)) !void {
    const protected_start = messages.items.len -| protected_tail;
    for (messages.items[0..protected_start]) |*message| {
        if (std.mem.eql(u8, message.role, "tool")) {
            if (try compactText(allocator, message.content)) |replacement| {
                if (message.owned) allocator.free(message.content);
                message.content = replacement;
                message.owned = true;
            }
        }
        for (message.calls) |*call| {
            if (try compactText(allocator, call.arguments)) |replacement| {
                allocator.free(call.arguments);
                call.arguments = replacement;
            }
        }
    }
    if (historyBytes(messages.items) <= budget) return;

    var index: usize = 2;
    const has_marker = messages.items.len > index and
        std.mem.eql(u8, messages.items[index].content, compaction_marker);
    if (has_marker) index += 1;
    var dropped = false;
    while (historyBytes(messages.items) > budget and index < messages.items.len -| protected_tail and
        std.mem.eql(u8, messages.items[index].role, "assistant"))
    {
        var end = index + 1;
        while (end < messages.items.len and std.mem.eql(u8, messages.items[end].role, "tool"))
            end += 1;
        if (end > messages.items.len -| protected_tail) break;
        for (index..end) |_| freeMessage(allocator, messages.orderedRemove(index));
        dropped = true;
    }
    if (dropped and !has_marker)
        try messages.insert(allocator, index, .{ .role = "user", .content = compaction_marker });
}

/// R7.1: file tools accept only relative paths without a `..` component.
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

/// Tool output as attached to the history: at most `tool_output_bytes` plus the suffix.
fn capped(allocator: Allocator, text: []const u8) ![]const u8 {
    if (text.len <= tool_output_bytes) return allocator.dupe(u8, text);
    return std.mem.concat(allocator, u8, &.{ text[0..tool_output_bytes], truncated_suffix });
}

/// Runs a shell command, keeping only the first `tool_output_bytes` (plus one
/// byte, enough for `capped` to see the overflow) of each stream while
/// draining the rest, so output size never fails the tool or grows memory.
/// The result is the exit status line (if abnormal), stdout, then stderr.
pub var shell_executable: []const u8 = "/bin/sh";

fn runShell(allocator: Allocator, io: Io, command: []const u8) ![]const u8 {
    var child = try std.process.spawn(io, .{
        .argv = &.{ shell_executable, "-c", command },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var streams_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(allocator, io, streams_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    var kept = [_]std.ArrayList(u8){ .empty, .empty };
    defer for (&kept) |*keep| keep.deinit(allocator);
    while (streams.fill(4096, .none)) |_| {
        for (&kept, 0..) |*keep, index| {
            const reader = streams.reader(index);
            const fresh = reader.buffered();
            const room = (tool_output_bytes + 1) -| keep.items.len;
            try keep.appendSlice(allocator, fresh[0..@min(fresh.len, room)]);
            reader.toss(fresh.len);
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |other| return other,
    }
    try streams.checkAnyError();
    const term = try child.wait(io);

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    switch (term) {
        .exited => |code| if (code != 0) try output.writer.print("exit {d}\n", .{code}),
        .signal => |signal| try output.writer.print("signal {d}\n", .{@intFromEnum(signal)}),
        .stopped => |signal| try output.writer.print("stopped {d}\n", .{@intFromEnum(signal)}),
        .unknown => |code| try output.writer.print("status {d}\n", .{code}),
    }
    try output.writer.writeAll(kept[0].items);
    try output.writer.writeAll(kept[1].items);
    return capped(allocator, output.written());
}

/// Dispatches one tool call against `dir` (bash runs in the process cwd, which
/// `-C` set). Every failure the model can act on comes back as an owned
/// `error: ...` string; only allocation failure propagates.
fn runTool(allocator: Allocator, io: Io, dir: Io.Dir, call: ToolCall) ![]const u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, call.arguments, .{}) catch
        return allocator.dupe(u8, "error: invalid tool arguments");
    defer parsed.deinit();
    const args = parsed.value;
    if (std.mem.eql(u8, call.name, "bash")) {
        const command = try argument(args, "cmd");
        return runShell(allocator, io, command) catch |err|
            std.fmt.allocPrint(allocator, "error: bash: {s}", .{@errorName(err)});
    }
    const path = try argument(args, "path");
    if (!safePath(path)) return allocator.dupe(u8, "error: path must stay inside the working directory");
    if (std.mem.eql(u8, call.name, "read")) {
        const data = dir.readFileAlloc(io, path, allocator, .unlimited) catch |err|
            return std.fmt.allocPrint(allocator, "error: read: {s}", .{@errorName(err)});
        defer allocator.free(data);
        return capped(allocator, data);
    }
    if (std.mem.eql(u8, call.name, "write")) {
        const content = try argument(args, "content");
        dir.writeFile(io, .{ .sub_path = path, .data = content }) catch |err|
            return std.fmt.allocPrint(allocator, "error: write: {s}", .{@errorName(err)});
        return std.fmt.allocPrint(allocator, "wrote {s}", .{path});
    }
    if (std.mem.eql(u8, call.name, "edit")) {
        const old = try argument(args, "old_string");
        const new = try argument(args, "new_string");
        if (old.len == 0) return allocator.dupe(u8, "error: old_string must not be empty");
        const data = dir.readFileAlloc(io, path, allocator, .unlimited) catch |err|
            return std.fmt.allocPrint(allocator, "error: edit: {s}", .{@errorName(err)});
        defer allocator.free(data);
        const matches = std.mem.count(u8, data, old);
        if (matches == 0) return allocator.dupe(u8, "error: old_string not found");
        if (matches > 1) return std.fmt.allocPrint(allocator, "error: old_string is not unique ({d} matches)", .{matches});
        const first = std.mem.indexOf(u8, data, old).?;
        const replacement = try std.mem.concat(allocator, u8, &.{ data[0..first], new, data[first + old.len ..] });
        defer allocator.free(replacement);
        dir.writeFile(io, .{ .sub_path = path, .data = replacement }) catch |err|
            return std.fmt.allocPrint(allocator, "error: edit: {s}", .{@errorName(err)});
        return std.fmt.allocPrint(allocator, "edited {s}", .{path});
    }
    return std.fmt.allocPrint(allocator, "error: unknown tool: {s}", .{call.name});
}

/// Transport failures, 429/5xx, and undecodable, truncated or stalled streams
/// are retried with the same bytes; a 4xx verdict, a malformed tool call and
/// exhaustion are fatal.
fn retryable(err: anyerror) bool {
    return switch (err) {
        error.ApiError, error.InvalidToolCall, error.OutOfMemory => false,
        else => true,
    };
}

/// R7.3/R7.4: full-jitter backoff, base/2 + rand(0..=base/2), with the base
/// growing per attempt. Callers never sleep after the final attempt.
fn backoff(io: Io, random: std.Random, attempt: usize) !void {
    const base: u64 = 200 * (attempt + 1);
    const wait = base / 2 + random.uintAtMost(u64, base / 2);
    try Io.sleep(io, .fromMilliseconds(@intCast(wait)), .awake);
}

/// Posts one request body until it yields an answer or the attempts run out.
fn requestAnswer(allocator: Allocator, io: Io, random: std.Random, connection: *Transport, key: []const u8, request: []const u8) !Answer {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var response = Response.init(allocator, io);
        defer response.deinit();
        const outcome = if (connection.post(allocator, key, request, response.sink())) |_|
            response.finish()
        else |err|
            err;
        return outcome catch |err| {
            if (!retryable(err) or attempt + 1 == max_attempts) return err;
            try backoff(io, random, attempt);
            continue;
        };
    }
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
    var seed: [8]u8 = undefined;
    Io.random(io, &seed);
    var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));
    const random = prng.random();
    var messages: std.ArrayList(Message) = .empty;
    defer {
        for (messages.items) |message| freeMessage(allocator, message);
        messages.deinit(allocator);
    }
    try messages.append(allocator, .{ .role = "system", .content = system_prompt });
    try messages.append(allocator, .{ .role = "user", .content = options.prompt });

    for (0..max_turns) |_| {
        try compactHistory(allocator, &messages);
        const request = try buildRequest(allocator, options.model, options.reasoning, messages.items);
        defer allocator.free(request);
        const answer = try requestAnswer(allocator, io, random, &connection, options.key, request);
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
            const result = runTool(allocator, io, Io.Dir.cwd(), call) catch |err|
                try std.fmt.allocPrint(allocator, "error: tool: {s}", .{@errorName(err)});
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

// ---------------------------------------------------------------------------
// Offline tests (no network): confinement, compaction, SSE decoding, request
// shape and tool dispatch.

const testing = std.testing;

test {
    _ = transport_mod;
}

test "safePath confines file tools to the working directory" {
    try testing.expect(safePath("stats.go"));
    try testing.expect(safePath("sub/dir/file.txt"));
    try testing.expect(!safePath(""));
    try testing.expect(!safePath("/etc/passwd"));
    try testing.expect(!safePath("../escape"));
    try testing.expect(!safePath("sub/../../escape"));
    try testing.expect(!safePath("..\\escape"));
}

test "compactText cuts once to 514 bytes and is idempotent" {
    const allocator = testing.allocator;
    try testing.expectEqual(@as(?[]u8, null), try compactText(allocator, "short"));
    const cut = (try compactText(allocator, "x" ** 600)).?;
    defer allocator.free(cut);
    try testing.expectEqual(compacted_bytes + compacted_suffix.len, cut.len);
    try testing.expect(std.mem.endsWith(u8, cut, compacted_suffix));
    try testing.expectEqual(@as(?[]u8, null), try compactText(allocator, cut));
}

/// Appends one (assistant tool call, tool result) group of the given sizes.
fn appendGroup(allocator: Allocator, messages: *std.ArrayList(Message), id: []const u8, arguments_len: usize, content_len: usize) !void {
    const calls = try allocator.alloc(ToolCall, 1);
    const arguments = try allocator.alloc(u8, arguments_len);
    @memset(arguments, 'a');
    calls[0] = .{ .id = try allocator.dupe(u8, id), .name = try allocator.dupe(u8, "bash"), .arguments = arguments };
    try messages.append(allocator, .{ .role = "assistant", .calls = calls, .owned = true });
    const content = try allocator.alloc(u8, content_len);
    @memset(content, 'c');
    try messages.append(allocator, .{ .role = "tool", .content = content, .tool_call_id = id, .owned = true });
}

fn freeHistory(allocator: Allocator, messages: *std.ArrayList(Message)) void {
    for (messages.items) |message| freeMessage(allocator, message);
    messages.deinit(allocator);
}

test "compactHistory step 1 cuts old results and arguments, protects the tail" {
    const allocator = testing.allocator;
    var messages: std.ArrayList(Message) = .empty;
    defer freeHistory(allocator, &messages);
    try messages.append(allocator, .{ .role = "system", .content = system_prompt });
    try messages.append(allocator, .{ .role = "user", .content = "task" });
    for (0..5) |_| try appendGroup(allocator, &messages, "call", 600, 30000);
    try testing.expect(historyBytes(messages.items) > budget);

    try compactHistory(allocator, &messages);
    try testing.expectEqual(12, messages.items.len);
    try testing.expectEqualStrings("system", messages.items[0].role);
    try testing.expectEqualStrings("task", messages.items[1].content);
    // groups 1-2 (indices 2..5) are older than the last six: cut to 514
    try testing.expectEqual(514, messages.items[2].calls[0].arguments.len);
    try testing.expectEqual(514, messages.items[3].content.len);
    try testing.expectEqual(514, messages.items[5].content.len);
    // groups 3-5 (indices 6..11) are protected
    try testing.expectEqual(600, messages.items[6].calls[0].arguments.len);
    try testing.expectEqual(30000, messages.items[11].content.len);
    try testing.expect(historyBytes(messages.items) <= budget);
    for (messages.items) |message| try testing.expect(!std.mem.eql(u8, message.content, compaction_marker));
}

test "compactHistory step 2 folds old groups into one marker, idempotently" {
    const allocator = testing.allocator;
    var messages: std.ArrayList(Message) = .empty;
    defer freeHistory(allocator, &messages);
    try messages.append(allocator, .{ .role = "system", .content = system_prompt });
    try messages.append(allocator, .{ .role = "user", .content = "task" });
    for (0..4) |_| try appendGroup(allocator, &messages, "old", 10, 10);
    for (0..3) |_| try appendGroup(allocator, &messages, "new", 40000, 40000);

    try compactHistory(allocator, &messages);
    try testing.expectEqual(9, messages.items.len);
    try testing.expectEqualStrings("system", messages.items[0].role);
    try testing.expectEqualStrings("task", messages.items[1].content);
    try testing.expectEqualStrings("user", messages.items[2].role);
    try testing.expectEqualStrings(compaction_marker, messages.items[2].content);
    for (messages.items[3..]) |message| {
        const id = if (message.calls.len > 0) message.calls[0].id else message.tool_call_id;
        try testing.expectEqualStrings("new", id);
    }
    try testing.expectEqual(40000, messages.items[3].calls[0].arguments.len);
    try testing.expectEqual(40000, messages.items[8].content.len);

    try compactHistory(allocator, &messages);
    try testing.expectEqual(9, messages.items.len);
    try testing.expectEqualStrings(compaction_marker, messages.items[2].content);
    try testing.expect(!std.mem.eql(u8, messages.items[3].content, compaction_marker));
}

/// Feeds a raw HTTP/1.1 response one byte at a time and reports whether the
/// transport would have kept reading.
fn feedBytes(response: *Response, bytes: []const u8) bool {
    var keep_reading = true;
    for (bytes, 0..) |_, index| keep_reading = Response.write(response, bytes[index..][0..1]);
    return keep_reading;
}

const sse_head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n";
const sse_tool_stream =
    ": KEEPALIVE\r\n\r\n" ++
    "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_9\",\"type\":\"function\",\"function\":{\"name\":\"ba\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\r\n\r\n" ++
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"cmd\\\":\\\"ec\"}}]},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"ho sse-ok\\\"}\"}}]},\"finish_reason\":null}]}\n\n" ++
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n";

test "Response assembles split tool calls across keepalives and CRLF" {
    var response = Response.init(testing.allocator, testing.io);
    defer response.deinit();
    try testing.expect(feedBytes(&response, sse_head ++ sse_tool_stream ++ "data: [DONE]\n\n"));
    const answer = try response.finish();
    defer {
        testing.allocator.free(answer.content);
        for (answer.calls) |call| freeCall(testing.allocator, call);
        testing.allocator.free(answer.calls);
    }
    try testing.expectEqualStrings("", answer.content);
    try testing.expectEqual(1, answer.calls.len);
    try testing.expectEqualStrings("call_9", answer.calls[0].id);
    try testing.expectEqualStrings("bash", answer.calls[0].name);
    try testing.expectEqualStrings("{\"cmd\":\"echo sse-ok\"}", answer.calls[0].arguments);
}

test "Response decodes chunked framing and content deltas" {
    const body = "data: {\"choices\":[{\"delta\":{\"content\":\"stream \"}}]}\n\ndata: {\"choices\":[{\"delta\":{\"content\":\"done\"}}]}\n\ndata: [DONE]\n\n";
    const raw = try std.fmt.allocPrint(testing.allocator, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n{x};ext\r\n{s}\r\n0\r\n\r\n", .{ 20, body[0..20], body.len - 20, body[20..] });
    defer testing.allocator.free(raw);
    var response = Response.init(testing.allocator, testing.io);
    defer response.deinit();
    try testing.expect(feedBytes(&response, raw));
    const answer = try response.finish();
    defer testing.allocator.free(answer.content);
    defer testing.allocator.free(answer.calls);
    try testing.expectEqualStrings("stream done", answer.content);
    try testing.expectEqual(0, answer.calls.len);
}

test "Response classifies truncated streams, error bodies and statuses" {
    var truncated = Response.init(testing.allocator, testing.io);
    defer truncated.deinit();
    try testing.expect(feedBytes(&truncated, sse_head ++ sse_tool_stream));
    try testing.expectError(error.IncompleteSse, truncated.finish());

    var cut = Response.init(testing.allocator, testing.io);
    defer cut.deinit();
    try testing.expect(!feedBytes(&cut, sse_head ++ "data: {\"choices\":[{\"delta\":{\"con\n\ndata: [DONE]\n\n"));
    try testing.expectError(error.InvalidResponse, cut.finish());

    var failed = Response.init(testing.allocator, testing.io);
    defer failed.deinit();
    try testing.expect(!feedBytes(&failed, sse_head ++ "data: {\"error\":{\"message\":\"rate limited\",\"code\":429}}\n\n"));
    try testing.expectError(error.InvalidResponse, failed.finish());

    var throttled = Response.init(testing.allocator, testing.io);
    defer throttled.deinit();
    try testing.expect(feedBytes(&throttled, "HTTP/1.1 429 Too Many Requests\r\nContent-Length: 2\r\n\r\n{}"));
    try testing.expectError(error.RetryableResponse, throttled.finish());

    var rejected = Response.init(testing.allocator, testing.io);
    defer rejected.deinit();
    try testing.expect(feedBytes(&rejected, "HTTP/1.1 400 Bad Request\r\n\r\n{}"));
    try testing.expectError(error.ApiError, rejected.finish());

    var headless = Response.init(testing.allocator, testing.io);
    defer headless.deinit();
    try testing.expectError(error.InvalidResponse, headless.finish());
}

test "Response stops reading once no data line has advanced state for idle_limit" {
    var response = Response.init(testing.allocator, testing.io);
    defer response.deinit();
    try testing.expect(feedBytes(&response, sse_head ++ ": keepalive\n\n"));
    response.last_progress = response.last_progress.subDuration(.fromNanoseconds(idle_limit.nanoseconds + std.time.ns_per_s));
    try testing.expect(!feedBytes(&response, ": keepalive\n\n"));
    try testing.expectError(error.IncompleteSse, response.finish());
}

test "buildRequest carries model, history, the four tools and stream" {
    const allocator = testing.allocator;
    var calls = [_]ToolCall{.{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"a\"}" }};
    const messages = [_]Message{
        .{ .role = "system", .content = system_prompt },
        .{ .role = "user", .content = "task" },
        .{ .role = "assistant", .calls = &calls },
        .{ .role = "tool", .content = "", .tool_call_id = "call_1" },
    };
    const request = try buildRequest(allocator, "stealth/ox-alpha", "", &messages);
    defer allocator.free(request);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, request, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqual(4, root.count());
    try testing.expectEqualStrings("stealth/ox-alpha", root.get("model").?.string);
    try testing.expect(root.get("stream").?.bool);
    const history = root.get("messages").?.array.items;
    try testing.expectEqual(4, history.len);
    try testing.expectEqual(157, history[0].object.get("content").?.string.len);
    try testing.expectEqual(2, history[2].object.count());
    try testing.expectEqualStrings("function", history[2].object.get("tool_calls").?.array.items[0].object.get("type").?.string);
    try testing.expectEqualStrings("", history[3].object.get("content").?.string);
    const tools = root.get("tools").?.array.items;
    try testing.expectEqual(4, tools.len);
    for (tools, [_][]const u8{ "bash", "read", "write", "edit" }) |tool, name|
        try testing.expectEqualStrings(name, tool.object.get("function").?.object.get("name").?.string);
}

fn callTool(dir: Io.Dir, name: []const u8, arguments: []const u8) ![]const u8 {
    return runTool(testing.allocator, testing.io, dir, .{ .id = "t", .name = name, .arguments = arguments });
}

fn expectTool(dir: Io.Dir, name: []const u8, arguments: []const u8, expected: []const u8) !void {
    const result = try callTool(dir, name, arguments);
    defer testing.allocator.free(result);
    try testing.expectEqualStrings(expected, result);
}

test "runTool write/read/edit round trip and spec error strings" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try expectTool(dir, "write", "{\"path\":\"a.txt\",\"content\":\"hello world\"}", "wrote a.txt");
    try expectTool(dir, "read", "{\"path\":\"a.txt\"}", "hello world");
    try expectTool(dir, "edit", "{\"path\":\"a.txt\",\"old_string\":\"world\",\"new_string\":\"zig\"}", "edited a.txt");
    try expectTool(dir, "read", "{\"path\":\"a.txt\"}", "hello zig");
    try expectTool(dir, "edit", "{\"path\":\"a.txt\",\"old_string\":\"nope\",\"new_string\":\"x\"}", "error: old_string not found");
    try expectTool(dir, "write", "{\"path\":\"b.txt\",\"content\":\"aXbXc\"}", "wrote b.txt");
    try expectTool(dir, "edit", "{\"path\":\"b.txt\",\"old_string\":\"X\",\"new_string\":\"y\"}", "error: old_string is not unique (2 matches)");
    try expectTool(dir, "edit", "{\"path\":\"b.txt\",\"old_string\":\"\",\"new_string\":\"y\"}", "error: old_string must not be empty");
    try expectTool(dir, "read", "{\"path\":\"a.txt\"}", "hello zig");
    try expectTool(dir, "nope", "{\"path\":\"a.txt\"}", "error: unknown tool: nope");
    try expectTool(dir, "read", "not json", "error: invalid tool arguments");
    try testing.expectError(error.MissingArgument, callTool(dir, "read", "{}"));
    const missing = try callTool(dir, "read", "{\"path\":\"missing.txt\"}");
    defer testing.allocator.free(missing);
    try testing.expect(std.mem.startsWith(u8, missing, "error: read: "));
}

test "runTool rejects paths that leave the working directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const confined = "error: path must stay inside the working directory";
    try expectTool(tmp.dir, "write", "{\"path\":\"../escape\",\"content\":\"x\"}", confined);
    try expectTool(tmp.dir, "read", "{\"path\":\"/etc/passwd\"}", confined);
    try expectTool(tmp.dir, "edit", "{\"path\":\"sub/../../x\",\"old_string\":\"a\",\"new_string\":\"b\"}", confined);
    try testing.expectError(error.FileNotFound, tmp.dir.readFileAlloc(testing.io, "../escape", testing.allocator, .unlimited));
}

test "runTool bash reports status, merges streams and caps output at 30014" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try expectTool(tmp.dir, "bash", "{\"cmd\":\"echo hi\"}", "hi\n");
    try expectTool(tmp.dir, "bash", "{\"cmd\":\"echo out; echo err >&2; exit 7\"}", "exit 7\nout\nerr\n");
    const big = try callTool(tmp.dir, "bash", "{\"cmd\":\"yes padding | head -c 400000\"}");
    defer testing.allocator.free(big);
    try testing.expectEqual(tool_output_bytes + truncated_suffix.len, big.len);
    try testing.expect(std.mem.endsWith(u8, big, truncated_suffix));
}
