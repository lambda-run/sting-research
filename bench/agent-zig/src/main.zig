const std = @import("std");
const agent = @import("agent.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var work_dir: ?[]const u8 = null;
    var prompt: ?[]const u8 = null;
    var model_override: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const value = args[index];
        if (std.mem.eql(u8, value, "-C")) {
            index += 1;
            if (index >= args.len) return usage();
            work_dir = args[index];
        } else if (std.mem.eql(u8, value, "--model")) {
            index += 1;
            if (index >= args.len) return usage();
            model_override = args[index];
        } else if (std.mem.eql(u8, value, "--stream")) {
            // Responses are always consumed as SSE (the profiler and the live
            // driver rely on it); the flag is accepted so callers that pass it
            // per the shared CLI contract still run.
        } else if (std.mem.startsWith(u8, value, "-")) {
            return usage();
        } else if (prompt == null) {
            prompt = value;
        } else return usage();
    }
    if (prompt == null) return usage();
    if (work_dir) |path| try std.process.setCurrentPath(init.io, path);

    const env = init.environ_map;
    agent.shell_executable = env.get("AGENT_SHELL") orelse "/bin/sh";
    const bai_key = env.get("BAI_API_KEY");
    const openrouter_key = env.get("OPENROUTER_API_KEY");
    const openai_key = env.get("OPENAI_API_KEY");
    const key = bai_key orelse openrouter_key orelse openai_key orelse return error.MissingApiKey;
    const default_url = if (bai_key != null)
        "https://api.b.ai/v1/chat/completions"
    else if (openrouter_key != null)
        "https://openrouter.ai/api/v1/chat/completions"
    else
        "https://api.openai.com/v1/chat/completions";
    const url = env.get("BAI_URL") orelse env.get("OPENROUTER_URL") orelse
        env.get("OPENAI_URL") orelse default_url;
    const default_model = if (openrouter_key != null) "z-ai/glm-5.3-flash" else "glm-5.3-flash";
    const model = model_override orelse env.get("MODEL") orelse default_model;
    const reasoning = env.get("REASONING_EFFORT") orelse "";
    const prefer_h2 = !std.mem.eql(u8, env.get("ZIG_HTTP2") orelse "1", "0");
    const trace_http = std.mem.eql(u8, env.get("HTTP_TRACE") orelse "0", "1");

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try agent.run(allocator, init.io, .{
        .url = url,
        .key = key,
        .model = model,
        .reasoning = reasoning,
        .prompt = prompt.?,
        .prefer_h2 = prefer_h2,
        .trace_http = trace_http,
    }, &stdout_writer.interface);
}

fn usage() error{InvalidArguments} {
    std.debug.print("usage: agent-zig [-C DIR] [--model NAME] [--stream] PROMPT\n", .{});
    return error.InvalidArguments;
}
