//! Shared fixtures and stubs for nanoui frontend tests.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const search = @import("../search.zig");
const panel_mod = @import("../panel.zig");
const shell_mod = @import("../shell.zig");
const permission = @import("../permission.zig");
const clipboard = @import("../clipboard.zig");
const board_mod = @import("../board.zig");
const mac = @import("../mac.zig");
const chrome = @import("../chrome.zig");
const icons = @import("../icons.zig");
const t = std.testing;

pub const screen: permission.Rect = .{ .x = 0, .y = 0, .w = 1440, .h = 900 };
pub const day = 86400;

pub const tmp_home_files = [_][]const u8{ "Documents/tax/2025-return.pdf", "Documents/notes.txt", "Music/kind-of-blue.flac" };

pub fn tmpCatalog(tmp: *std.testing.TmpDir) !search.Catalog {
    for (tmp_home_files) |p| {
        try tmp.dir.createDirPath(t.io, std.fs.path.dirname(p).?);
        try tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "" });
    }
    try tmp.dir.createDirPath(t.io, "Apps/Calculator.app/Contents");
    try tmp.dir.createDirPath(t.io, "Apps/Calendar.app/Contents");
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var cat: search.Catalog = .{ .gpa = t.allocator };
    errdefer cat.deinit();
    const apps = try std.fs.path.join(t.allocator, &.{ root, "Apps" });
    defer t.allocator.free(apps);
    try search.scanApps(&cat, t.io, apps);
    const idx = try std.fs.path.join(t.allocator, &.{ root, "names.flix" });
    defer t.allocator.free(idx);
    try cat.buildIndex(idx, root);
    return cat;
}

pub const WakeSignal = struct {
    sem: std.Io.Semaphore = .{ .permits = 0 },

    pub fn wake(ctx: ?*anyopaque) void {
        const w: *WakeSignal = @ptrCast(@alignCast(ctx));
        w.sem.post(t.io);
    }

    pub fn binding(w: *WakeSignal) search.Wake {
        return .{ .ctx = w, .wake = wake };
    }

    pub fn iconBinding(w: *WakeSignal) icons.Wake {
        return .{ .ctx = w, .wake = wake };
    }

    pub fn wait(w: *WakeSignal) void {
        w.sem.waitUncancelable(t.io);
    }
};

pub const FakeClock = struct {
    now: f64 = 0,
    step: f64 = 0,
    pub fn read(ctx: ?*anyopaque) f64 {
        const c: *FakeClock = @ptrCast(@alignCast(ctx));
        defer c.now += c.step;
        return c.now;
    }
    pub fn advance(c: *FakeClock, seconds: f64) void {
        c.now += seconds;
    }
    pub fn binding(c: *FakeClock) panel_mod.Clock {
        return .{ .ctx = c, .read = read };
    }
};

pub const StubHooks = struct {
    requests: u32 = 0,
    clock: FakeClock = .{},
    pub fn request(ctx: ?*anyopaque) void {
        const h: *StubHooks = @ptrCast(@alignCast(ctx));
        h.requests += 1;
    }
    pub fn icon(_: ?*anyopaque, _: []const u8, _: icons.Kind) ?icons.Image {
        return null;
    }
    /// Every date, whatever its seconds' type, as the same one.
    pub fn date(comptime Seconds: type) fn (?*anyopaque, Seconds, std.mem.Allocator) []const u8 {
        return struct {
            fn at(_: ?*anyopaque, _: Seconds, _: std.mem.Allocator) []const u8 {
                return "Today at 9:41 AM";
            }
        }.at;
    }
    pub fn hooks(h: *StubHooks) panel_mod.Hooks {
        return .{ .ctx = h, .clock = h.clock.binding(), .request = request, .app_icon = icon, .describe_date = date(i64), .detailed_date = date(f64) };
    }
};

pub fn countRows(rows: []const search.Row, kind: search.Kind) usize {
    var n: usize = 0;
    for (rows) |r| n += @intFromBool(r.kind == kind);
    return n;
}

pub fn fillAlphaBehind(tester: *ui.Tester, label: []const u8) ?f32 {
    const nodes = tester.ctx.nodes.items;
    for (nodes) |n| switch (n.content) {
        .text => |tx| if (std.mem.eql(u8, tx.str, label)) {
            var at = n.parent;
            while (at < nodes.len) : (at = nodes[at].parent) {
                if (nodes[at].style.background) |fill| return fill.a;
            }
        },
        else => {},
    };
    return null;
}

pub fn pointAt(tester: *ui.Tester, label: []const u8) !void {
    const at = tester.findText(label) orelse return error.TextNotDrawn;
    tester.moveTo(at.x + at.w / 2, at.y + at.h / 2);
}

pub fn addNumberedApps(cat: *search.Catalog, count: usize) !void {
    for (0..count) |i| {
        try cat.addApp(try std.fmt.allocPrint(t.allocator, "/Applications/App {d:0>2}.app", .{i}));
    }
}

pub fn picture(png: []const u8) clipboard.Capture {
    return .{ .image = .{ .name = "PNG Image", .png = png, .thumbnail = "thumb", .width = 10, .height = 10 } };
}

pub const valid_png: [73]u8 = blk: {
    var out: [73]u8 = undefined;
    @memcpy(out[0..8], "\x89PNG\r\n\x1a\n");
    const ihdr = "IHDR" ++ "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00";
    std.mem.writeInt(u32, out[8..12], 13, .big);
    @memcpy(out[12..29], ihdr);
    std.mem.writeInt(u32, out[29..33], std.hash.Crc32.hash(ihdr), .big);
    const raw = [_]u8{ 0, 255, 64, 32, 255 };
    var idat: [4 + 2 + 5 + raw.len + 4]u8 = undefined;
    @memcpy(idat[0..4], "IDAT");
    idat[4] = 0x78;
    idat[5] = 0x01;
    idat[6] = 0x01;
    std.mem.writeInt(u16, idat[7..9], raw.len, .little);
    std.mem.writeInt(u16, idat[9..11], ~@as(u16, raw.len), .little);
    @memcpy(idat[11..16], &raw);
    std.mem.writeInt(u32, idat[16..20], std.hash.Adler32.hash(&raw), .big);
    std.mem.writeInt(u32, out[33..37], idat.len - 4, .big);
    @memcpy(out[37..57], &idat);
    std.mem.writeInt(u32, out[57..61], std.hash.Crc32.hash(&idat), .big);
    std.mem.writeInt(u32, out[61..65], 0, .big);
    @memcpy(out[65..69], "IEND");
    std.mem.writeInt(u32, out[69..73], std.hash.Crc32.hash("IEND"), .big);
    break :blk out;
};

pub const TmpStore = struct {
    tmp: std.testing.TmpDir,
    images: []const u8,
    db: [:0]const u8,

    pub fn init() !TmpStore {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
        const images = try std.fs.path.join(t.allocator, &.{ root, "images" });
        errdefer t.allocator.free(images);
        const db = try std.fs.path.joinZ(t.allocator, &.{ root, "clipboard.sqlite3" });
        return .{ .tmp = tmp, .images = images, .db = db };
    }

    pub fn deinit(s: *TmpStore) void {
        t.allocator.free(s.images);
        t.allocator.free(s.db);
        s.tmp.cleanup();
    }

    pub fn size(s: *TmpStore, sub: []const u8) u64 {
        return (s.tmp.dir.statFile(t.io, sub, .{}) catch return 0).size;
    }
};

/// History in memory, its pictures in a folder `ts` owns, as on disk.
pub fn openMemory(ts: *const TmpStore) !clipboard.Store {
    return clipboard.Store.open(":memory:", ts.images);
}

/// The board over a history in memory and no apps or files. Fill `store`
/// between `init` and `show`; the fixture must not move after `init`.
pub const BoardFixture = struct {
    ts: TmpStore,
    store: clipboard.Store,
    cat: search.Catalog,
    hooks: StubHooks,
    p: panel_mod.Panel,
    tester: ui.Tester,
    shown: bool,

    pub fn init(f: *BoardFixture) !void {
        f.ts = try TmpStore.init();
        errdefer f.ts.deinit();
        f.store = try openMemory(&f.ts);
        f.cat = .{ .gpa = t.allocator };
        f.hooks = .{};
        f.p = .init(t.allocator, &f.cat, &f.store, f.hooks.hooks());
        f.shown = false;
    }

    /// Opens the board and draws it at its own size until it rests.
    pub fn show(f: *BoardFixture) !void {
        f.p.showClipboard();
        const m = board_mod.board_metrics;
        try f.tester.init(t.allocator, .init(&f.p, panel_mod.Panel.view), .{ .width = m.width, .height = m.height });
        f.shown = true;
        f.tester.settle(1);
    }

    /// `n` texts, "entry number 0" the oldest.
    pub fn seed(f: *BoardFixture, n: usize) !void {
        var buf: [32]u8 = undefined;
        for (0..n) |i| _ = try f.store.add(.{ .text = try std.fmt.bufPrint(&buf, "entry number {d}", .{i}) }, "x", "Notes", @floatFromInt(1000 + i));
    }

    pub fn deinit(f: *BoardFixture) void {
        if (f.shown) f.tester.deinit();
        f.p.deinit();
        f.cat.deinit();
        f.store.close();
        f.ts.deinit();
    }
};

/// Search/board panel fixture with optional TmpDir catalog, in-memory store,
/// custom hooks, and offscreen `ui.Tester`. The fixture must not move after `init`.
pub const PanelFixture = struct {
    pub const Options = struct {
        tmp_catalog: bool = false,
        extra_apps: []const []const u8 = &.{},
        with_store: bool = false,
        catalog: ?*search.Catalog = null,
        store: ?*clipboard.Store = null,
        hooks: ?panel_mod.Hooks = null,
        clock_now: f64 = 0,
        with_tester: bool = true,
        width: f32 = chrome.metrics.width,
        height: f32 = chrome.metrics.expanded_height,
        settle: ?f32 = null,
    };

    tmp: std.testing.TmpDir = undefined,
    has_tmp: bool = false,
    ts: TmpStore = undefined,
    store: clipboard.Store = undefined,
    has_store: bool = false,
    cat: search.Catalog = undefined,
    owns_cat: bool = false,
    hooks: StubHooks = .{},
    p: panel_mod.Panel = undefined,
    tester: ui.Tester = undefined,
    has_tester: bool = false,

    pub fn init(f: *PanelFixture, opts: Options) !void {
        f.has_tmp = false;
        f.has_store = false;
        f.owns_cat = false;
        f.has_tester = false;
        f.hooks = .{ .clock = .{ .now = opts.clock_now } };

        if (opts.catalog == null) {
            if (opts.tmp_catalog or opts.extra_apps.len > 0) {
                f.tmp = t.tmpDir(.{});
                f.has_tmp = true;
                errdefer f.tmp.cleanup();
                for (opts.extra_apps) |app| try f.tmp.dir.createDirPath(t.io, app);
                f.cat = try tmpCatalog(&f.tmp);
            } else {
                f.cat = .{ .gpa = t.allocator };
            }
            f.owns_cat = true;
        }
        errdefer {
            if (f.owns_cat) f.cat.deinit();
            if (f.has_tmp) f.tmp.cleanup();
        }

        if (opts.with_store) {
            f.ts = try TmpStore.init();
            errdefer f.ts.deinit();
            f.store = try openMemory(&f.ts);
            f.has_store = true;
        }
        errdefer if (f.has_store) {
            f.store.close();
            f.ts.deinit();
        };

        const cat_ptr = opts.catalog orelse &f.cat;
        const store_ptr = opts.store orelse if (f.has_store) &f.store else null;
        const hooks = opts.hooks orelse f.hooks.hooks();
        f.p = panel_mod.Panel.init(t.allocator, cat_ptr, store_ptr, hooks);
        errdefer f.p.deinit();

        if (opts.with_tester) {
            try f.startTester(opts.width, opts.height, opts.settle);
        }
    }

    pub fn startTester(f: *PanelFixture, width: f32, height: f32, settle: ?f32) !void {
        std.debug.assert(!f.has_tester);
        try f.tester.init(t.allocator, .init(&f.p, panel_mod.Panel.view), .{ .width = width, .height = height });
        f.has_tester = true;
        if (settle) |dt| f.tester.settle(dt);
    }

    pub fn deinit(f: *PanelFixture) void {
        if (f.has_tester) f.tester.deinit();
        f.p.deinit();
        if (f.owns_cat) f.cat.deinit();
        if (f.has_store) {
            f.store.close();
            f.ts.deinit();
        }
        if (f.has_tmp) f.tmp.cleanup();
    }
};

pub const HostSpy = struct {
    clock: FakeClock = .{ .now = 1000 },
    change_count: isize = 1,
    clip_text: []const u8 = "",
    fail_next_read: bool = false,
    trusted: bool = true,
    front_pid: i32 = 77,
    front_bundle: []const u8 = "com.apple.Safari",
    front_name: []const u8 = "Safari",
    own_pid_val: i32 = 42,
    opened: std.ArrayList([]u8) = .empty,
    revealed: std.ArrayList([]u8) = .empty,
    clipboard_writes: usize = 0,
    deliver_checks: usize = 0,
    read_board_calls: usize = 0,
    pasteboard_reads: usize = 0,
    icon_calls: std.atomic.Value(usize) = .init(0),
    decode_calls: std.atomic.Value(usize) = .init(0),
    main_thread_calls: std.atomic.Value(usize) = .init(0),
    main_thread_id: ?std.Thread.Id = null,
    entered: ?*std.Io.Semaphore = null,
    gate: ?*std.Io.Semaphore = null,
    finished: ?*std.Io.Semaphore = null,
    null_icons: bool = false,

    pub fn deinit(spy: *HostSpy) void {
        for (spy.opened.items) |s| t.allocator.free(s);
        spy.opened.deinit(t.allocator);
        for (spy.revealed.items) |s| t.allocator.free(s);
        spy.revealed.deinit(t.allocator);
    }

    fn openTarget(ctx: ?*anyopaque, target: []const u8) void {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        const copy = t.allocator.dupe(u8, target) catch return;
        spy.opened.append(t.allocator, copy) catch t.allocator.free(copy);
    }

    fn revealTarget(ctx: ?*anyopaque, path: []const u8) void {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        const copy = t.allocator.dupe(u8, path) catch return;
        spy.revealed.append(t.allocator, copy) catch t.allocator.free(copy);
    }

    fn writeClipboard(ctx: ?*anyopaque, _: clipboard.Kind, _: []const u8, _: ?[]const u8) void {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        spy.clipboard_writes += 1;
    }

    fn frontmost(ctx: ?*anyopaque, arena: std.mem.Allocator) mac.RunningApp {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        return .{
            .pid = spy.front_pid,
            .bundle_id = arena.dupe(u8, spy.front_bundle) catch "",
            .name = arena.dupe(u8, spy.front_name) catch "",
        };
    }

    fn ownPid(ctx: ?*anyopaque) i32 {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        return spy.own_pid_val;
    }

    fn canDeliver(ctx: ?*anyopaque) bool {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        spy.deliver_checks += 1;
        return spy.trusted;
    }

    fn changeCount(ctx: ?*anyopaque) isize {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        return spy.change_count;
    }

    fn readBoard(ctx: ?*anyopaque, turn: ?*anyopaque, run: *const fn (?*anyopaque, clipboard.Pasteboard) anyerror!bool) anyerror!bool {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        if (spy.fail_next_read) {
            spy.fail_next_read = false;
            return error.SqliteBusy;
        }
        spy.read_board_calls += 1;
        const pb: clipboard.Pasteboard = .{
            .ctx = spy,
            .has_type = struct {
                fn f(c: ?*anyopaque, _: []const u8) bool {
                    @as(*HostSpy, @ptrCast(@alignCast(c))).pasteboard_reads += 1;
                    return false;
                }
            }.f,
            .file_paths = struct {
                fn f(c: ?*anyopaque, _: std.mem.Allocator) []const []const u8 {
                    @as(*HostSpy, @ptrCast(@alignCast(c))).pasteboard_reads += 1;
                    return &.{};
                }
            }.f,
            .image_byte_count = struct {
                fn f(c: ?*anyopaque) ?usize {
                    @as(*HostSpy, @ptrCast(@alignCast(c))).pasteboard_reads += 1;
                    return null;
                }
            }.f,
            .image = struct {
                fn f(c: ?*anyopaque, _: std.mem.Allocator) ?clipboard.PastedImage {
                    @as(*HostSpy, @ptrCast(@alignCast(c))).pasteboard_reads += 1;
                    return null;
                }
            }.f,
            .text = struct {
                fn f(c: ?*anyopaque, _: std.mem.Allocator) []const u8 {
                    const s: *HostSpy = @ptrCast(@alignCast(c));
                    s.pasteboard_reads += 1;
                    return s.clip_text;
                }
            }.f,
        };
        return run(turn, pb);
    }

    pub const sample_icon_bgra = [_]u8{
        10, 20, 30, 255, 40,  50,  60,  200,
        70, 80, 90, 150, 100, 110, 120, 255,
    };

    pub fn iconPixels(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        const idx = spy.icon_calls.fetchAdd(1, .seq_cst);
        if (spy.main_thread_id) |tid| {
            if (std.Thread.getCurrentId() == tid) _ = spy.main_thread_calls.fetchAdd(1, .seq_cst);
        }
        if (idx == 0) {
            if (spy.entered) |sem| sem.post(t.io);
            if (spy.gate) |sem| sem.waitUncancelable(t.io);
            if (spy.finished) |sem| sem.post(t.io);
        }
        if (spy.null_icons) return null;
        const bgra = gpa.dupe(u8, &sample_icon_bgra) catch return null;
        return .{ .bgra = bgra, .width = 2, .height = 2 };
    }

    pub fn decodePixels(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: []const u8, _: u32, _: u32) ?mac.Icon {
        const spy: *HostSpy = @ptrCast(@alignCast(ctx));
        const idx = spy.decode_calls.fetchAdd(1, .seq_cst);
        if (spy.main_thread_id) |tid| {
            if (std.Thread.getCurrentId() == tid) _ = spy.main_thread_calls.fetchAdd(1, .seq_cst);
        }
        if (idx == 0) {
            if (spy.entered) |sem| sem.post(t.io);
            if (spy.gate) |sem| sem.waitUncancelable(t.io);
            if (spy.finished) |sem| sem.post(t.io);
        }
        if (spy.null_icons) return null;
        const bgra = gpa.dupe(u8, &sample_icon_bgra) catch return null;
        return .{ .bgra = bgra, .width = 2, .height = 2 };
    }

    pub fn host(spy: *HostSpy) shell_mod.Host {
        return .{
            .ctx = spy,
            .clock = spy.clock.binding(),
            .open = openTarget,
            .reveal = revealTarget,
            .write_clipboard = writeClipboard,
            .frontmost_app = frontmost,
            .own_pid = ownPid,
            .can_deliver_paste = canDeliver,
            .pasteboard_change_count = changeCount,
            .read_pasteboard = readBoard,
            .icon_pixels = iconPixels,
            .decode_pixels = decodePixels,
        };
    }
};

/// Windowless Shell fixture with optional clipboard store, icon worker, and
/// offscreen `ui.Tester`. The fixture must not move after `init`.
pub const ShellFixture = struct {
    pub const Options = struct {
        with_store: bool = true,
        catalog: ?*search.Catalog = null,
        spy: HostSpy = .{},
        with_icon_worker: bool = false,
        icon_wake: ?icons.Wake = null,
        with_tester: bool = false,
        width: f32 = board_mod.board_metrics.width,
        height: f32 = board_mod.board_metrics.height,
        scale: f32 = 1,
    };

    ts: TmpStore = undefined,
    store: clipboard.Store = undefined,
    has_store: bool = false,
    cat: search.Catalog = undefined,
    owns_cat: bool = false,
    spy: HostSpy = .{},
    wake: WakeSignal = .{},
    sh: shell_mod.Shell = undefined,
    tester: ui.Tester = undefined,
    has_tester: bool = false,

    pub fn init(f: *ShellFixture, opts: Options) !void {
        f.has_store = false;
        f.owns_cat = false;
        f.has_tester = false;
        f.spy = opts.spy;
        f.wake = .{};
        errdefer f.spy.deinit();

        if (opts.with_store) {
            f.ts = try TmpStore.init();
            errdefer f.ts.deinit();
            f.store = try openMemory(&f.ts);
            f.has_store = true;
        }
        errdefer if (f.has_store) {
            f.store.close();
            f.ts.deinit();
        };

        if (opts.catalog == null) {
            f.cat = .{ .gpa = t.allocator };
            f.owns_cat = true;
        }
        errdefer if (f.owns_cat) f.cat.deinit();

        const cat_ptr = opts.catalog orelse &f.cat;
        const store_ptr = if (f.has_store) &f.store else null;
        f.sh.init(t.allocator, cat_ptr, store_ptr, f.spy.host());
        errdefer f.sh.deinit();

        if (opts.icon_wake) |wake| {
            f.sh.startIconWorker(t.io, wake);
        } else if (opts.with_icon_worker) {
            f.sh.startIconWorker(t.io, f.wake.iconBinding());
        }

        if (opts.with_tester) {
            try f.startTester(opts.width, opts.height, opts.scale);
        }
    }

    pub fn startTester(f: *ShellFixture, width: f32, height: f32, scale: f32) !void {
        std.debug.assert(!f.has_tester);
        try f.tester.init(t.allocator, f.sh.view(), .{ .width = width, .height = height, .scale = scale });
        f.has_tester = true;
    }

    pub fn deinit(f: *ShellFixture) void {
        if (f.has_tester) f.tester.deinit();
        f.sh.deinit();
        if (f.owns_cat) f.cat.deinit();
        if (f.has_store) {
            f.store.close();
            f.ts.deinit();
        }
        f.spy.deinit();
    }
};
