//! The apps Search Source over a temporary apps folder: scan, refresh, query, frequent apps, and the folder watch.
const std = @import("std");
const search = @import("../search.zig");
const panel_mod = @import("../panel.zig");
const clipboard = @import("../clipboard.zig");
const h = @import("helpers.zig");
const t = std.testing;

const Bundle = struct {
    display_name: []const u8 = "",
    bundle_name: []const u8 = "",
    bundle_id: []const u8 = "",
};

const AppsFolder = struct {
    tmp: std.testing.TmpDir,
    path: []const u8,

    fn init() !AppsFolder {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(t.io, "Apps");
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
        return .{ .tmp = tmp, .path = try std.fs.path.join(t.allocator, &.{ root, "Apps" }) };
    }

    fn deinit(f: *AppsFolder) void {
        t.allocator.free(f.path);
        f.tmp.cleanup();
    }

    fn add(f: *AppsFolder, file_name: []const u8, b: Bundle) !void {
        var sub: std.ArrayList(u8) = .empty;
        defer sub.deinit(t.allocator);
        try sub.print(t.allocator, "Apps/{s}/Contents", .{file_name});
        try f.tmp.dir.createDirPath(t.io, sub.items);
        var plist: std.ArrayList(u8) = .empty;
        defer plist.deinit(t.allocator);
        try plist.appendSlice(t.allocator,
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            \\<plist version="1.0">
            \\<dict>
            \\
        );
        if (b.display_name.len > 0) try plist.print(t.allocator, "<key>CFBundleDisplayName</key><string>{s}</string>\n", .{b.display_name});
        if (b.bundle_name.len > 0) try plist.print(t.allocator, "<key>CFBundleName</key><string>{s}</string>\n", .{b.bundle_name});
        if (b.bundle_id.len > 0) try plist.print(t.allocator, "<key>CFBundleIdentifier</key><string>{s}</string>\n", .{b.bundle_id});
        try plist.appendSlice(t.allocator, "</dict>\n</plist>\n");
        try sub.appendSlice(t.allocator, "/Info.plist");
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = sub.items, .data = plist.items });
    }

    fn rename(f: *AppsFolder, old: []const u8, new: []const u8) !void {
        var from_buf: [std.posix.PATH_MAX]u8 = undefined;
        var to_buf: [std.posix.PATH_MAX]u8 = undefined;
        const from = try std.fmt.bufPrint(&from_buf, "Apps/{s}", .{old});
        const to = try std.fmt.bufPrint(&to_buf, "Apps/{s}", .{new});
        try f.tmp.dir.rename(from, f.tmp.dir, to, t.io);
    }

    fn remove(f: *AppsFolder, file_name: []const u8) !void {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        try f.tmp.dir.deleteTree(t.io, try std.fmt.bufPrint(&buf, "Apps/{s}", .{file_name}));
    }

    fn appPath(f: *const AppsFolder, buf: []u8, file_name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ f.path, file_name });
    }
};

fn waitWake(wake: *h.WakeSignal) !void {
    const deadline: std.Io.Timeout = .{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(2), .clock = .awake }) };
    try wake.sem.waitTimeout(t.io, deadline);
}

fn appPaths(arena: std.mem.Allocator, cat: *search.Catalog, text: []const u8) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (try cat.query(arena, text)) |r| if (r.kind == .app) try paths.append(arena, std.fs.path.basename(r.path));
    return paths.items;
}

fn expectApps(cat: *search.Catalog, text: []const u8, want: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try appPaths(arena.allocator(), cat, text);
    try t.expectEqual(want.len, got.len);
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
}

test "an app added to the apps folder after the first scan is listed after a refresh" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("Alpha.app", .{});
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);
    try expectApps(&cat, "beta", &.{});

    try f.add("Beta.app", .{});
    try cat.refreshApps(t.io);

    try expectApps(&cat, "beta", &.{"Beta.app"});
    try expectApps(&cat, "alpha", &.{"Alpha.app"});
}

test "an app renamed after the first scan is listed under its new name, and its old path is gone" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("Antigravity.app", .{});
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);

    try f.rename("Antigravity.app", "agy.app");
    try cat.refreshApps(t.io);

    try expectApps(&cat, "agy", &.{"agy.app"});
    try expectApps(&cat, "antigravity", &.{});
}

test "a bundle renamed to canary.app matches its display and bundle names and shows its display name" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("canary.app", .{ .display_name = "Google Chrome Canary", .bundle_name = "Chrome Canary", .bundle_id = "com.google.Chrome.canary" });
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);

    for ([_][]const u8{ "google chrome canary", "chrome canary", "canary", "goo" }) |q| try expectApps(&cat, q, &.{"canary.app"});
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const rows = try cat.query(arena.allocator(), "google chrome canary");
    try t.expectEqualStrings("Google Chrome Canary", rows[0].title);
}

test "an app matched by its display name ranks as high as one matched by its file name" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("canary.app", .{ .display_name = "Google Chrome Canary" });
    try f.add("Google Chrome Canary Helper.app", .{});
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);

    try expectApps(&cat, "google", &.{ "canary.app", "Google Chrome Canary Helper.app" });
}

test "two apps that share a display name are both listed" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("one.app", .{ .display_name = "Twin" });
    try f.add("two.app", .{ .display_name = "Twin" });
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try appPaths(arena.allocator(), &cat, "twin");
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expect(!std.mem.eql(u8, got[0], got[1]));
}

test "a removed app leaves the query rows and the frequent-apps suggestions" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("Alpha.app", .{ .bundle_id = "test.alpha" });
    try f.add("Beta.app", .{ .bundle_id = "test.beta" });
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);
    var ts = try h.TmpStore.init();
    defer ts.deinit();
    var store = try clipboard.Store.open(ts.db, ts.images);
    defer store.close();
    var hooks: h.StubHooks = .{};
    hooks.clock.advance(1000);
    var p = panel_mod.Panel.init(t.allocator, &cat, &store, hooks.hooks());
    defer p.deinit();
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    p.ask(.{ .open = try f.appPath(&buf, "Alpha.app") });
    p.ask(.{ .open = try f.appPath(&buf, "Beta.app") });
    p.pending = null;
    try t.expectEqual(@as(usize, 2), p.frequentApps().len);

    try f.remove("Alpha.app");
    try cat.refreshApps(t.io);

    try expectApps(&cat, "alpha", &.{});
    const rows = p.frequentApps();
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expectEqualStrings("Beta.app", std.fs.path.basename(rows[0].path));
}

test "a renamed app keeps its place in the frequent-apps suggestions, under its new path and display name" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("Antigravity.app", .{ .display_name = "Antigravity", .bundle_id = "com.google.antigravity" });
    try f.add("Other.app", .{ .bundle_id = "test.other" });
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);
    var ts = try h.TmpStore.init();
    defer ts.deinit();
    var store = try clipboard.Store.open(ts.db, ts.images);
    defer store.close();
    var hooks: h.StubHooks = .{};
    hooks.clock.advance(1000);
    var p = panel_mod.Panel.init(t.allocator, &cat, &store, hooks.hooks());
    defer p.deinit();
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    for (0..3) |_| p.ask(.{ .open = try f.appPath(&buf, "Antigravity.app") });
    p.ask(.{ .open = try f.appPath(&buf, "Other.app") });
    p.pending = null;

    try f.rename("Antigravity.app", "agy.app");
    try cat.refreshApps(t.io);

    const rows = p.frequentApps();
    try t.expectEqual(@as(usize, 2), rows.len);
    try t.expectEqualStrings("agy.app", std.fs.path.basename(rows[0].path));
    try t.expectEqualStrings("Antigravity", rows[0].title);
    try t.expectEqualStrings("Other.app", std.fs.path.basename(rows[1].path));
}

test "a search during a background app refresh returns rows from the old list until the new one is adopted" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("Alpha.app", .{});
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);
    var wake: h.WakeSignal = .{};
    cat.startWorker(t.io, wake.binding());

    try f.rename("Alpha.app", "Alphabet.app");
    cat.requestAppRefresh(.rescan);
    try waitWake(&wake);

    try expectApps(&cat, "alpha", &.{"Alpha.app"});
    try t.expectEqual(search.Poll.stale, cat.poll(.idle));
    try expectApps(&cat, "alpha", &.{"Alphabet.app"});
}

test "a reveal rescans only when an apps folder changed since the last scan" {
    var f = try AppsFolder.init();
    defer f.deinit();
    try f.add("Alpha.app", .{});
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);
    var wake: h.WakeSignal = .{};
    cat.startWorker(t.io, wake.binding());

    const before = cat.apps_generation;
    cat.requestAppRefresh(.check);
    cat.requestAppRefresh(.rescan);
    try waitWake(&wake);
    _ = cat.poll(.idle);
    try t.expectEqual(before + 1, cat.apps_generation);

    try f.add("Beta.app", .{});
    cat.requestAppRefresh(.check);
    try waitWake(&wake);
    _ = cat.poll(.idle);
    try expectApps(&cat, "beta", &.{"Beta.app"});
}

test "a bundle created under a watched apps folder is in the catalog within 2 s" {
    var f = try AppsFolder.init();
    defer f.deinit();
    var cat: search.Catalog = .{ .gpa = t.allocator };
    defer cat.deinit();
    try search.scanApps(&cat, t.io, f.path);
    var wake: h.WakeSignal = .{};
    cat.startWorker(t.io, wake.binding());
    try cat.watchAppFolders();

    try f.add("Fresh.app", .{});
    const deadline: std.Io.Timeout = .{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(2), .clock = .awake }) };
    while (cat.apps.items.len == 0) {
        wake.sem.waitTimeout(t.io, deadline) catch break;
        _ = cat.poll(.idle);
    }
    try expectApps(&cat, "fresh", &.{"Fresh.app"});
}
