const std = @import("std");
const assert = std.debug.assert;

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
    try runStep(io, cwd, &.{ "codesign", "--verify", "--deep", "--strict", bundle_path });
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "codesign", "-d", "-r-", bundle_path },
        .cwd = .{ .path = cwd },
        .expand_arg0 = .expand,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const designated = findLineStarting(res.stdout, "designated => ") orelse
        findLineStarting(res.stderr, "designated => ");
    if (!res.term.success() or designated == null or !hasCryptographicRequirement(designated.?)) {
        std.debug.print(
            "test-nanoui: bundle designated requirement must include a cryptographic anchor (cdhash, certificate leaf, or anchor):\n{s}{s}",
            .{ res.stdout, res.stderr },
        );
        std.process.exit(1);
    }
}

fn findLineStarting(text: []const u8, prefix: []const u8) ?[]const u8 {
    assert(prefix.len > 0);
    var it = std.mem.splitScalar(u8, text, '\n');
    var count: u32 = 0;
    while (count < 4096) : (count += 1) {
        const raw = it.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, prefix)) return line;
    }
    assert(count <= 4096);
    return null;
}

fn hasCryptographicRequirement(designated: []const u8) bool {
    if (!std.mem.startsWith(u8, designated, "designated => ")) return false;
    const expr = designated["designated => ".len..];
    return std.mem.indexOf(u8, expr, "cdhash") != null or
        std.mem.indexOf(u8, expr, "certificate leaf") != null or
        std.mem.indexOf(u8, expr, "anchor ") != null;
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
    if (!term.success()) std.process.exit(1);
}

test "hasCryptographicRequirement enforces cryptographic anchor" {
    try std.testing.expect(hasCryptographicRequirement(
        "designated => cdhash H\"0123456789abcdef0123456789abcdef01234567\"",
    ));
    try std.testing.expect(hasCryptographicRequirement(
        "designated => identifier \"com.nanospot.app\" and certificate leaf = H\"deadbeef\"",
    ));
    try std.testing.expect(hasCryptographicRequirement(
        "designated => identifier \"com.nanospot.app\" and anchor apple generic and certificate leaf[subject.OU] = TEAMID",
    ));
    try std.testing.expect(!hasCryptographicRequirement(
        "designated => identifier \"com.nanospot.app\"",
    ));
    try std.testing.expect(!hasCryptographicRequirement(
        "# designated => cdhash H\"0123456789abcdef0123456789abcdef01234567\"",
    ));
}

test "findLineStarting locates designated requirement line" {
    const sample =
        "Executable=/tmp/Nanospot.app/Contents/MacOS/nanospot\n" ++
        "designated => cdhash H\"0123456789abcdef0123456789abcdef01234567\"\n";
    try std.testing.expectEqualStrings(
        "designated => cdhash H\"0123456789abcdef0123456789abcdef01234567\"",
        findLineStarting(sample, "designated => ").?,
    );
    try std.testing.expect(findLineStarting("# designated => cdhash H\"00\"\n", "designated => ") == null);
}
