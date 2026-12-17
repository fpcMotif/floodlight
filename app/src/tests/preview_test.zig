//! Quick Look preview directory hardening, symlink rejection, active preview
//! ownership tracking, and startup/cleanup sweep tests.
const std = @import("std");
const pasteboard = @import("../mac/pasteboard.zig");
const t = std.testing;

const sample_png = "\x89PNG\r\n\x1a\npreview-payload";

fn statMode(path: []const u8) !std.c.mode_t {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0);
    var st: std.c.Stat = undefined;
    if (std.c.stat(path_z, &st) != 0) return error.StatFailed;
    return st.mode;
}

fn pathExists(path: []const u8) bool {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    return std.c.access(path_z, 0) == 0;
}

test "isPrivatePreviewRoot rejects empty, relative, and world-writable /tmp paths" {
    try t.expect(!pasteboard.isPrivatePreviewRoot(""));
    try t.expect(!pasteboard.isPrivatePreviewRoot("relative/tmp"));
    try t.expect(!pasteboard.isPrivatePreviewRoot("/tmp"));
    try t.expect(!pasteboard.isPrivatePreviewRoot("/tmp/sub"));
    try t.expect(!pasteboard.isPrivatePreviewRoot("/private/tmp"));
    try t.expect(!pasteboard.isPrivatePreviewRoot("/private/tmp/sub"));
    try t.expect(pasteboard.isPrivatePreviewRoot("/var/folders/aa/bb/T"));
    try t.expect(pasteboard.isPrivatePreviewRoot("/Users/alice/Library/Application Support/Nanospot"));
}

test "previewFileIn creates a 0o700 NanospotPreviews directory and 0o600 unique files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];

    const first = pasteboard.previewFileIn(t.allocator, root, 42, sample_png) orelse return error.ExpectedPreviewFile;
    defer t.allocator.free(first);
    const second = pasteboard.previewFileIn(t.allocator, root, 42, sample_png) orelse return error.ExpectedPreviewFile;
    defer t.allocator.free(second);

    try t.expect(!std.mem.eql(u8, first, second));

    const dir_path = try std.fs.path.join(t.allocator, &.{ root, "NanospotPreviews" });
    defer t.allocator.free(dir_path);

    const dir_mode = try statMode(dir_path);
    try t.expectEqual(@as(std.c.mode_t, std.c.S.IFDIR), dir_mode & std.c.S.IFMT);
    try t.expectEqual(@as(std.c.mode_t, 0o700), dir_mode & 0o7777);

    const file_mode = try statMode(first);
    try t.expectEqual(@as(std.c.mode_t, std.c.S.IFREG), file_mode & std.c.S.IFMT);
    try t.expectEqual(@as(std.c.mode_t, 0o600), file_mode & 0o7777);

    const contents = try std.Io.Dir.cwd().readFileAlloc(t.io, first, t.allocator, .limited(1024));
    defer t.allocator.free(contents);
    try t.expectEqualStrings(sample_png, contents);
}

test "previewFileIn rejects a symlinked or loose-permission NanospotPreviews directory" {
    {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(t.io, "decoy", .default_dir);
        try tmp.dir.symLink(t.io, "decoy", "NanospotPreviews", .{});
        var root_buf: [std.posix.PATH_MAX]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];

        try t.expect(pasteboard.previewFileIn(t.allocator, root, 1, sample_png) == null);
    }

    {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDir(t.io, "NanospotPreviews", .default_dir);
        var root_buf: [std.posix.PATH_MAX]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];
        var dir_buf: [std.posix.PATH_MAX]u8 = undefined;
        const dir_z = try std.fmt.bufPrintSentinel(&dir_buf, "{s}/NanospotPreviews", .{root}, 0);
        try t.expectEqual(@as(c_int, 0), std.c.chmod(dir_z, 0o755));

        try t.expect(pasteboard.previewFileIn(t.allocator, root, 2, sample_png) == null);
    }
}

test "writePreviewFileAt rejects pre-existing symlinks without clobbering their target" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "victim.txt", .data = "untouched" });

    var root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];
    var dir_buf: [std.posix.PATH_MAX]u8 = undefined;
    const dir_z = try std.fmt.bufPrintSentinel(&dir_buf, "{s}/NanospotPreviews", .{root}, 0);
    const dir_fd = pasteboard.openOrCreateVerifiedPreviewDir(dir_z) orelse return error.ExpectedPreviewDir;
    defer _ = std.c.close(dir_fd);

    const victim_path = try std.fs.path.join(t.allocator, &.{ root, "victim.txt" });
    defer t.allocator.free(victim_path);
    try tmp.dir.symLink(t.io, victim_path, "NanospotPreviews/trap.png", .{});

    try t.expect(!pasteboard.writePreviewFileAt(dir_fd, "trap.png", sample_png));

    const victim = try std.Io.Dir.cwd().readFileAlloc(t.io, victim_path, t.allocator, .limited(1024));
    defer t.allocator.free(victim);
    try t.expectEqualStrings("untouched", victim);
}

test "ActivePreview unlinks managed previews on switch and close without touching user files" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];

    const first = pasteboard.previewFileIn(t.allocator, root, 10, sample_png) orelse return error.ExpectedPreviewFile;
    defer t.allocator.free(first);
    const second = pasteboard.previewFileIn(t.allocator, root, 11, sample_png) orelse return error.ExpectedPreviewFile;
    defer t.allocator.free(second);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "user-document.txt", .data = "keep me" });
    const user_file = try std.fs.path.join(t.allocator, &.{ root, "user-document.txt" });
    defer t.allocator.free(user_file);

    var tracker: pasteboard.ActivePreview = .{};
    tracker.replace(first, true);
    try t.expect(pathExists(first));

    // Switching to another managed preview unlinks the previous one.
    tracker.replace(second, true);
    try t.expect(!pathExists(first));
    try t.expect(pathExists(second));

    // Switching to a user-owned file unlinks the previous managed preview and does not track the user file.
    tracker.replace(user_file, false);
    try t.expect(!pathExists(second));
    try t.expect(tracker.activePath() == null);
    try t.expect(pathExists(user_file));

    // Closing Quick Look leaves the user-owned file intact.
    tracker.clear();
    try t.expect(pathExists(user_file));
}

test "sweepPreviewsIn removes leftover files and ignores symlinked preview directories" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];

    const first = pasteboard.previewFileIn(t.allocator, root, 21, sample_png) orelse return error.ExpectedPreviewFile;
    defer t.allocator.free(first);
    const second = pasteboard.previewFileIn(t.allocator, root, 22, sample_png) orelse return error.ExpectedPreviewFile;
    defer t.allocator.free(second);

    try t.expect(pathExists(first));
    try t.expect(pathExists(second));

    pasteboard.sweepPreviewsIn(root);
    try t.expect(!pathExists(first));
    try t.expect(!pathExists(second));

    // A symlinked NanospotPreviews directory must never be swept.
    var decoy_tmp = t.tmpDir(.{});
    defer decoy_tmp.cleanup();
    try decoy_tmp.dir.createDir(t.io, "decoy", .default_dir);
    try decoy_tmp.dir.writeFile(t.io, .{ .sub_path = "decoy/keep.txt", .data = "safe" });
    try decoy_tmp.dir.symLink(t.io, "decoy", "NanospotPreviews", .{});
    var decoy_root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const decoy_root = decoy_root_buf[0..try decoy_tmp.dir.realPath(t.io, &decoy_root_buf)];
    const keep_path = try std.fs.path.join(t.allocator, &.{ decoy_root, "decoy", "keep.txt" });
    defer t.allocator.free(keep_path);

    pasteboard.sweepPreviewsIn(decoy_root);
    try t.expect(pathExists(keep_path));
}
