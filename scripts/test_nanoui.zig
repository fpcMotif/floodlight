const std = @import("std");
const assert = std.debug.assert;

const expected_req = "designated => identifier \"com.nanospot.app\"";

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const zig_bin = if (args.len >= 2) args[1] else "zig";
    assert(zig_bin.len > 0);

    const root = try std.process.currentPathAlloc(init.io, arena);
    assert(root.len > 0);
    const app_dir = try std.fs.path.join(arena, &.{ root, "app" });
    const build_dir = try std.fs.path.join(arena, &.{ root, ".build" });

    try runStep(init.io, app_dir, &.{
        zig_bin,
        "fmt",
        "--check",
        "build.zig",
        "build.zig.zon",
        "src",
    });
    try runStep(init.io, app_dir, &.{ zig_bin, "build", "test", "--summary", "all" });
    try runStep(init.io, app_dir, &.{ zig_bin, "build", "bundle", "--release" });

    const bundle_path = try std.fs.path.join(arena, &.{ app_dir, "zig-out/Nanospot.app" });
    const bin_path = try std.fs.path.join(arena, &.{ bundle_path, "Contents/MacOS/nanospot" });
    try verifyNonEmptyFile(init.io, bin_path);
    try verifyCodesign(gpa, init.io, app_dir, bundle_path);

    try std.Io.Dir.cwd().createDirPath(init.io, build_dir);
    const snap_path = try std.fs.path.join(arena, &.{ build_dir, "nanoui-panel.png" });
    const snap_arg = try std.fmt.allocPrint(arena, "--nanoui-snapshot={s}", .{snap_path});
    try runStep(init.io, app_dir, &.{ bin_path, snap_arg, "--nanoui-script=type:cal" });
    try verifyNonEmptyFile(init.io, snap_path);

    try runStep(init.io, app_dir, &.{ zig_bin, "build", "bench", "--release" });
}

fn verifyCodesign(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    bundle_path: []const u8,
) !void {
    assert(cwd.len > 0);
    assert(bundle_path.len > 0);
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "codesign", "-d", "-r-", bundle_path },
        .cwd = .{ .path = cwd },
        .expand_arg0 = .expand,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const has_in_out = std.mem.indexOf(u8, res.stdout, expected_req) != null;
    const has_in_err = std.mem.indexOf(u8, res.stderr, expected_req) != null;
    if (!res.term.eql(.success) or (!has_in_out and !has_in_err)) {
        std.debug.print(
            "test-nanoui: bundle designated requirement must name com.nanospot.app:\n{s}{s}",
            .{ res.stdout, res.stderr },
        );
        std.process.exit(1);
    }
}

fn verifyNonEmptyFile(io: std.Io, path: []const u8) !void {
    assert(path.len > 0);
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    assert(st.kind == .file);
    if (st.size == 0) return error.EmptyArtifact;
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
