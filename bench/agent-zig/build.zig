const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // ReleaseSmall unless -Doptimize says otherwise: the artifact size is a tracked metric.
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode") orelse .ReleaseSmall;
    const exe = b.addExecutable(.{
        .name = "agent-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .unwind_tables = .none,
            .omit_frame_pointer = true,
        }),
    });
    linkNative(exe.root_module);
    exe.root_module.strip = optimize != .Debug;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run agent-zig").dependOn(&run.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/agent.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    linkNative(tests.root_module);
    b.step("test", "Run offline unit tests").dependOn(&b.addRunArtifact(tests).step);
}

/// libc plus the TLS and HTTP/2 libraries the transport binds through @cImport.
fn linkNative(module: *std.Build.Module) void {
    module.link_libc = true;
    module.linkSystemLibrary("ssl", .{});
    module.linkSystemLibrary("crypto", .{});
    module.linkSystemLibrary("nghttp2", .{});
}
