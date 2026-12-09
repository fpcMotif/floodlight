const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const zig_bin = if (args.len >= 2) args[1] else "zig";
    assert(zig_bin.len > 0);

    const root = try std.process.currentPathAlloc(init.io, arena);
    assert(root.len > 0);
    const core_dir = try std.fs.path.join(arena, &.{ root, "core" });
    const scripts_dir = try std.fs.path.join(arena, &.{ root, "scripts" });

    try runStep(init.io, core_dir, &.{ zig_bin, "fmt", "--check", "build.zig", "src" });
    try runStep(init.io, root, &.{ zig_bin, "fmt", "--check", scripts_dir });
    try runStep(init.io, core_dir, &.{ zig_bin, "build", "test", "--summary", "all" });

    const other = if (builtin.os.tag == .macos) "x86_64-linux" else "aarch64-macos";
    const other_arg = try std.fmt.allocPrint(arena, "-Dtarget={s}", .{other});
    const other_prefix = try std.fmt.allocPrint(arena, "{s}/.build/core-{s}", .{ root, other });
    const native_prefix = try std.fmt.allocPrint(arena, "{s}/.build/core", .{root});

    try runStep(init.io, core_dir, &.{
        zig_bin,
        "build",
        "--release",
        other_arg,
        "--prefix",
        other_prefix,
    });
    try runStep(init.io, core_dir, &.{
        zig_bin,
        "build",
        "--release",
        "--prefix",
        native_prefix,
    });

    const nscore = try std.fs.path.join(arena, &.{ native_prefix, "bin/nscore" });
    const smoke_index = try std.fs.path.join(arena, &.{ native_prefix, "smoke.flix" });
    try runStep(init.io, core_dir, &.{ nscore, "index", root, smoke_index });
    try runStep(init.io, core_dir, &.{ nscore, "search", smoke_index, "build", "zig" });
    try runStep(init.io, core_dir, &.{ nscore, "bench", smoke_index });
}

fn runStep(io: std.Io, cwd: []const u8, argv: []const []const u8) !void {
    assert(cwd.len > 0);
    assert(argv.len > 0);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .expand_arg0 = .expand,
    });
    errdefer child.kill(io);
    const term = try child.wait(io);
    if (!term.eql(.success)) std.process.exit(1);
}
