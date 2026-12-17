//! Windowless controller for Panel Presence, Search Session, Session Retention,
//! Selected-Result Actions, and Clipboard Capture.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const search = @import("search.zig");
const panel_mod = @import("panel.zig");
const board_mod = @import("board.zig");
const clipboard = @import("clipboard.zig");
const presence = @import("presence.zig");
const chrome = @import("chrome.zig");
const icons_mod = @import("icons.zig");
const mac = @import("mac.zig");

const metrics = chrome.metrics;
const default_display_scale: f32 = 2;

/// Icons drawn per session at most; all go when the session is forgotten.
pub const max_icons: usize = icons_mod.max_icons;

pub const Size = struct {
    w: f32,
    h: f32,
};

pub const WindowOp = union(enum) {
    none,
    place_unseen: Size,
    place_seen: Size,
    place_front: Size,
    reveal,
    resize: Size,
    hide,
};

pub const PasteOp = union(enum) {
    none,
    prompt_accessibility,
    deliver: i32,
};

pub const PasteDelivery = struct {
    pub const max_tries: u8 = 40;

    pub const Phase = enum { idle, activating, settling };

    pub const Step = enum { none, fail, poll, settle, post };

    phase: Phase = .idle,
    pid: i32 = 0,
    tries: u8 = 0,

    pub fn begin(p: *PasteDelivery, pid: i32, active_after_activate: ?bool) Step {
        std.debug.assert(pid > 0);
        p.pid = pid;
        p.tries = 0;
        const active = active_after_activate orelse return p.stop(.fail);
        p.phase = if (active) .settling else .activating;
        std.debug.assert(p.pid > 0 and p.phase != .idle);
        return if (active) .settle else .poll;
    }

    pub fn pendingPid(p: *const PasteDelivery) ?i32 {
        if (p.phase == .idle) return null;
        std.debug.assert(p.pid > 0);
        return p.pid;
    }

    pub fn step(p: *PasteDelivery, target_active: ?bool) Step {
        switch (p.phase) {
            .idle => return .none,
            .activating => {
                const active = target_active orelse return p.stop(.fail);
                if (active) {
                    p.phase = .settling;
                    return .settle;
                }
                p.tries += 1;
                std.debug.assert(p.tries <= max_tries);
                if (p.tries >= max_tries) return p.stop(.fail);
                return .poll;
            },
            .settling => return p.stop(if (target_active orelse false) .post else .fail),
        }
    }

    pub fn cancel(p: *PasteDelivery) void {
        _ = p.stop(.none);
    }

    fn stop(p: *PasteDelivery, outcome: Step) Step {
        p.phase = .idle;
        p.pid = 0;
        std.debug.assert(p.pendingPid() == null);
        return outcome;
    }
};

pub const ActionOp = union(enum) {
    none,
    open: []const u8,
    reveal: []const u8,
};

pub const BoardMenuChoice = enum(u3) {
    paste = 0,
    copy = 1,
    preview = 2,
    reveal = 3,
    toggle_pin = 4,
    delete = 5,

    pub fn fromIndex(i: usize) ?BoardMenuChoice {
        return if (i <= 5) @fromBackingInt(@intCast(i)) else null;
    }
};

pub const Outcome = struct {
    window: WindowOp = .none,
    action: ActionOp = .none,
    paste: PasteOp = .none,
    redraw: bool = false,
    release_idle: bool = false,
    entrance_timer: bool = false,
    expiry_ms: ?u32 = null,
    /// Owned by `Shell.menu_arena` until the next `⌘K` menu opens or `Shell.deinit`.
    actions_menu: ?clipboard.Entry = null,
    open_settings: bool = false,
};

pub const FrameOutcome = struct {
    reveal: bool = false,
    retry_frame: bool = false,
};

pub const ReadPasteboardFn = *const fn (
    ctx: ?*anyopaque,
    turn_ctx: ?*anyopaque,
    run: *const fn (turn_ctx: ?*anyopaque, board: clipboard.Pasteboard) anyerror!bool,
) anyerror!bool;

pub const Host = struct {
    ctx: ?*anyopaque = null,
    clock: clipboard.Clock = .wall_clock,
    on_request: *const fn (ctx: ?*anyopaque) void = noOp,
    on_suggest: *const fn (ctx: ?*anyopaque, seq: u64, query: []const u8) void = noSuggest,
    open: *const fn (ctx: ?*anyopaque, target: []const u8) void = noTarget,
    reveal: *const fn (ctx: ?*anyopaque, path: []const u8) void = noTarget,
    copy: *const fn (ctx: ?*anyopaque, target: []const u8) void = noTarget,
    write_clipboard: *const fn (ctx: ?*anyopaque, kind: clipboard.Kind, text: []const u8, png: ?[]const u8) bool = noWriteClipboard,
    /// Returned strings live in `arena`; `Shell` dupes into its own allocator when kept.
    frontmost_app: *const fn (ctx: ?*anyopaque, arena: std.mem.Allocator) mac.RunningApp = noFrontmostApp,
    own_pid: *const fn (ctx: ?*anyopaque) i32 = noPid,
    can_deliver_paste: *const fn (ctx: ?*anyopaque) bool = notTrusted,
    pasteboard_change_count: *const fn (ctx: ?*anyopaque) isize = zeroChangeCount,
    read_pasteboard: ReadPasteboardFn = noReadPasteboard,
    preview_path: *const fn (ctx: ?*anyopaque, path: []const u8) void = noTarget,
    preview_image: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, id: i64, stored: []const u8, fallback_png: []const u8) void = noPreviewImage,
    icon_pixels: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8, px: f64) ?mac.Icon = noIcon,
    decode_pixels: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, bytes: []const u8, max_w: u32, max_h: u32) ?mac.Icon = noDecode,
    relative_date: *const fn (ctx: ?*anyopaque, secs: i64, arena: std.mem.Allocator) []const u8 = stubDateI64,
    detailed_date: *const fn (ctx: ?*anyopaque, secs: f64, arena: std.mem.Allocator) []const u8 = stubDateF64,
    retention_seconds: ?*const fn (ctx: ?*anyopaque, default_seconds: f64) f64 = null,
};

pub fn noOp(_: ?*anyopaque) void {}
pub fn noSuggest(_: ?*anyopaque, _: u64, _: []const u8) void {}
fn noTarget(_: ?*anyopaque, _: []const u8) void {}
fn noWriteClipboard(_: ?*anyopaque, kind: clipboard.Kind, _: []const u8, png: ?[]const u8) bool {
    return kind != .image or (png != null and png.?.len > 0);
}
fn noFrontmostApp(_: ?*anyopaque, _: std.mem.Allocator) mac.RunningApp {
    return .{};
}
fn noPid(_: ?*anyopaque) i32 {
    return -1;
}
fn notTrusted(_: ?*anyopaque) bool {
    return false;
}
fn zeroChangeCount(_: ?*anyopaque) isize {
    return 0;
}
fn noReadPasteboard(_: ?*anyopaque, _: ?*anyopaque, _: *const fn (?*anyopaque, clipboard.Pasteboard) anyerror!bool) anyerror!bool {
    return false;
}
fn noPreviewImage(_: ?*anyopaque, _: std.mem.Allocator, _: i64, _: []const u8, _: []const u8) void {}
fn noIcon(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
    return null;
}
fn noDecode(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: u32, _: u32) ?mac.Icon {
    return null;
}
fn stubDateI64(_: ?*anyopaque, _: i64, _: std.mem.Allocator) []const u8 {
    return "Today at 9:41 AM";
}
fn stubDateF64(_: ?*anyopaque, _: f64, _: std.mem.Allocator) []const u8 {
    return "Today at 9:41 AM";
}

fn macHostOpen(_: ?*anyopaque, target: []const u8) void {
    mac.open(target);
}
fn macHostReveal(_: ?*anyopaque, path: []const u8) void {
    mac.reveal(path);
}
fn macHostCopy(_: ?*anyopaque, target: []const u8) void {
    mac.copy(target);
}
fn macHostWriteClipboard(_: ?*anyopaque, kind: clipboard.Kind, text: []const u8, png: ?[]const u8) bool {
    return mac.writeClipboard(kind, text, png);
}
fn macHostFrontmostApp(_: ?*anyopaque, arena: std.mem.Allocator) mac.RunningApp {
    return mac.frontmostApp(arena);
}
fn macHostOwnPid(_: ?*anyopaque) i32 {
    return mac.ownPid();
}
fn macHostCanDeliverPaste(_: ?*anyopaque) bool {
    return mac.canDeliverPaste();
}
fn macHostPasteboardChangeCount(_: ?*anyopaque) isize {
    return mac.pasteboardChangeCount();
}
fn macHostReadPasteboard(_: ?*anyopaque, turn_ctx: ?*anyopaque, run: *const fn (?*anyopaque, clipboard.Pasteboard) anyerror!bool) anyerror!bool {
    var reader = mac.PasteboardReader.begin();
    defer reader.end();
    return run(turn_ctx, reader.pasteboard());
}
fn macHostPreviewPath(_: ?*anyopaque, path: []const u8) void {
    mac.togglePreview(path);
}
fn macHostPreviewImage(_: ?*anyopaque, gpa: std.mem.Allocator, id: i64, stored: []const u8, fallback_png: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const png = mac.pngBytes(arena.allocator(), stored) orelse fallback_png;
    const path = mac.previewFile(gpa, id, png) orelse return;
    defer gpa.free(path);

    mac.togglePreview(path);
}
fn macHostIconPixels(_: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8, px: f64) ?mac.Icon {
    return mac.iconPixels(gpa, path, px);
}
fn macHostDecodePixels(_: ?*anyopaque, gpa: std.mem.Allocator, bytes: []const u8, max_w: u32, max_h: u32) ?mac.Icon {
    return mac.decodePixels(gpa, bytes, max_w, max_h);
}
fn macHostRelativeDate(_: ?*anyopaque, secs: i64, arena: std.mem.Allocator) []const u8 {
    return mac.relativeDate(secs, arena);
}
fn macHostDetailedDate(_: ?*anyopaque, secs: f64, arena: std.mem.Allocator) []const u8 {
    return mac.detailedDate(secs, arena);
}
fn macHostRetentionSeconds(_: ?*anyopaque, default_seconds: f64) f64 {
    return mac.retentionSeconds(default_seconds);
}

/// Production macOS host adapter delegating to `mac.*`.
pub fn macHost(
    ctx: ?*anyopaque,
    on_request: *const fn (?*anyopaque) void,
    on_suggest: *const fn (?*anyopaque, u64, []const u8) void,
) Host {
    return .{
        .ctx = ctx,
        .clock = .wall_clock,
        .on_request = on_request,
        .on_suggest = on_suggest,
        .open = macHostOpen,
        .reveal = macHostReveal,
        .copy = macHostCopy,
        .write_clipboard = macHostWriteClipboard,
        .frontmost_app = macHostFrontmostApp,
        .own_pid = macHostOwnPid,
        .can_deliver_paste = macHostCanDeliverPaste,
        .pasteboard_change_count = macHostPasteboardChangeCount,
        .read_pasteboard = macHostReadPasteboard,
        .preview_path = macHostPreviewPath,
        .preview_image = macHostPreviewImage,
        .icon_pixels = macHostIconPixels,
        .decode_pixels = macHostDecodePixels,
        .relative_date = macHostRelativeDate,
        .detailed_date = macHostDetailedDate,
        .retention_seconds = macHostRetentionSeconds,
    };
}

pub const Shell = struct {
    gpa: std.mem.Allocator,
    store: ?*clipboard.Store,
    host: Host,
    panel: panel_mod.Panel,
    presence: presence.Presence,
    icons: icons_mod.Cache,
    paste_target: mac.RunningApp = .{},
    paste: PasteDelivery = .{},
    host_warmed: bool = false,
    display_scale: f32 = default_display_scale,
    change_count: isize = 0,
    submitting: bool = false,
    menu_arena: std.heap.ArenaAllocator,
    scratch_arena: std.heap.ArenaAllocator,
    active_out: ?*Outcome = null,

    /// Initializes `s` in place; `s` holds self-referential pointers and must not move.
    pub fn init(
        s: *Shell,
        gpa: std.mem.Allocator,
        catalog: *search.Catalog,
        store: ?*clipboard.Store,
        host: Host,
    ) void {
        s.* = .{
            .gpa = gpa,
            .store = store,
            .host = host,
            .panel = undefined,
            .presence = .{
                .effects = .{
                    .ctx = s,
                    .run = runPresence,
                    .last_frame_valid = lastFrameValid,
                },
            },
            .icons = undefined,
            .menu_arena = .init(gpa),
            .scratch_arena = .init(gpa),
        };
        s.panel.initInPlace(gpa, catalog, store, .{
            .ctx = s,
            .clock = host.clock,
            .request = panelRequest,
            .app_icon = appIcon,
            .lookup_image = lookupImage,
            .decode_image = decodeImage,
            .image_failed = imageFailed,
            .describe_date = describeDate,
            .detailed_date = detailedDate,
            .suggest = suggestHook,
        });
        s.icons.initInPlace(gpa, metrics.top_hit_icon_size * default_display_scale);
        std.debug.assert(s.panel.hooks.ctx == @as(?*anyopaque, s));
        std.debug.assert(s.presence.effects.ctx == @as(?*anyopaque, s));
    }

    pub fn deinit(s: *Shell) void {
        s.endSubmit();
        s.icons.deinit();
        s.freePasteTarget();
        s.scratch_arena.deinit();
        s.menu_arena.deinit();
        s.panel.deinit();
        s.* = undefined;
    }

    pub fn view(s: *Shell) ui.View {
        return .init(s, renderView);
    }

    fn renderView(s: *Shell, c: *ui.Context) void {
        s.display_scale = @max(1, c.scale);
        panel_mod.Panel.view(&s.panel, c);
        if (s.panel.mode == .clipboard) s.syncBoardFirstPage();
    }

    pub fn isHidden(s: *const Shell) bool {
        return s.presence.isHidden();
    }

    pub fn panelSize(s: *const Shell) Size {
        return .{ .w = s.panel.panelWidth(), .h = s.panel.panelHeight() };
    }

    pub fn syncPasteboardCount(s: *Shell) void {
        s.change_count = s.host.pasteboard_change_count(s.host.ctx);
    }

    pub fn hotKey(s: *Shell, which: mac.HotKey, focused: bool) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        switch (which) {
            .search => s.presence.search(focused, s.panel.mode == .clipboard),
            .clipboard => s.presence.board(focused, s.panel.mode == .clipboard),
        }
        if (!s.isHidden()) {
            s.paste.cancel();
            out.redraw = true;
        }
        return out;
    }

    pub fn launched(s: *Shell, guiding: bool) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        s.prefetchFrequentIcons();
        s.presence.launched(guiding);
        return out;
    }

    pub fn reopened(s: *Shell) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        s.presence.reopened();
        return out;
    }

    pub fn focusLost(s: *Shell, quick_look_open: bool) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        s.presence.focusLost(quick_look_open);
        return out;
    }

    pub fn entranceTimedOut(s: *Shell) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        s.presence.entranceTimedOut();
        return out;
    }

    pub fn settle(s: *Shell, a: panel_mod.Action) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        s.presence.settle(a);
        if (!s.isHidden()) out.redraw = true;
        return out;
    }

    pub fn framePresented(s: *Shell, presenting: bool) FrameOutcome {
        if (presenting) s.panel.notePresented();
        const retry = !presenting and s.presence.wantsPresentedFrame();
        const revealed = s.presence.framePresented(presenting);
        return .{ .reveal = revealed, .retry_frame = retry };
    }

    pub fn applyPending(s: *Shell) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        if (s.panel.pending) |a| {
            s.panel.pending = null;
            var should_settle = true;
            switch (a) {
                .open => |path| out.action = .{ .open = path },
                .reveal => |path| out.action = .{ .reveal = path },
                .copy => |row| s.host.copy(s.host.ctx, row.path),
                .hide, .show_search => {},
                .settings => out.open_settings = true,
                .clipboard => |b| should_settle = s.applyBoardAction(b, &out),
            }
            if (should_settle) s.presence.settle(a);
            if (out.action == .none) s.endSubmit();
            if (!s.isHidden() and out.actions_menu == null) out.redraw = true;
            return out;
        }
        out.window = .{ .resize = .{ .w = s.panel.width, .h = s.panel.height } };
        return out;
    }

    pub fn boardMenuItems(s: *Shell, arena: std.mem.Allocator, e: clipboard.Entry) [6]mac.MenuItem {
        const cmd = mac.command_modifier;
        return .{
            .{ .title = s.panel.board.pasteLabel(arena), .key = "\r", .modifiers = 0 },
            .{ .title = "Copy", .key = "c", .modifiers = cmd },
            .{ .title = "Quick Look", .key = " ", .modifiers = 0, .enabled = s.panel.board.previewable(&e), .separator_before = true },
            .{ .title = "Show in Finder", .key = "r", .modifiers = cmd, .enabled = e.filePath() != null },
            .{ .title = if (e.pinned_at != null) "Unpin" else "Pin", .key = ".", .modifiers = cmd, .separator_before = true },
            .{ .title = "Delete", .key = "d", .modifiers = cmd },
        };
    }

    pub fn applyBoardMenu(s: *Shell, e: clipboard.Entry, choice: BoardMenuChoice) Outcome {
        var out: Outcome = .{};
        const prev = s.active_out;
        s.active_out = &out;
        defer s.active_out = prev;

        switch (choice) {
            .paste => {
                if (s.writeEntry(e)) {
                    s.presence.settle(.{ .clipboard = .{ .paste = e } });
                }
            },
            .copy => _ = s.writeEntry(e),
            .preview => s.previewEntry(e),
            .reveal => if (e.filePath()) |path| {
                out.action = .{ .reveal = path };
                s.presence.settle(.{ .clipboard = .{ .reveal = path } });
            },
            .toggle_pin => {
                s.panel.board.togglePinId(e.id);
                s.syncBoardFirstPage();
            },
            .delete => {
                s.panel.board.deleteId(e.id);
                s.syncBoardFirstPage();
            },
        }
        if (!s.isHidden()) out.redraw = true;
        return out;
    }

    pub fn expireRetention(s: *Shell) Outcome {
        var out: Outcome = .{};
        s.panel.disarmExpiry();
        s.syncRetention();
        if (s.panel.expire()) {
            if (s.isHidden()) {
                s.evictIdleSession(true, true);
                out.release_idle = true;
            }
        } else {
            out.expiry_ms = s.panel.armExpiry();
        }
        return out;
    }

    pub fn pollSearch(s: *Shell) Outcome {
        return .{ .redraw = s.panel.poll() and !s.isHidden() };
    }

    pub fn startIconWorker(s: *Shell, io: std.Io, wake: icons_mod.Wake) void {
        s.icons.setDecoder(s.host.ctx, s.host.decode_pixels);
        s.icons.startWorker(io, s.host.ctx, s.host.icon_pixels, wake);
    }

    pub fn pollIcons(s: *Shell) Outcome {
        const changed = s.icons.poll();
        if (changed) s.panel.forgetPresented();
        return .{ .redraw = changed and !s.isHidden() };
    }

    pub fn prefetchFrequentIcons(s: *Shell) void {
        for (s.panel.frequentApps()) |row| s.icons.prefetch(row.path, .app);
    }

    /// Runs the host's one-time cold calls (the accessibility check and the
    /// date formatters). Call at launch: on the first hide it cost 25 ms
    /// before `orderOut:` (#195).
    pub fn warmHost(s: *Shell) void {
        if (s.host_warmed) return;
        var date_buf: [128]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&date_buf);
        _ = s.host.can_deliver_paste(s.host.ctx);
        _ = s.host.detailed_date(s.host.ctx, s.host.clock.now(), fba.allocator());
        fba.reset();
        _ = s.host.detailed_date(s.host.ctx, 0, fba.allocator());
        s.host_warmed = true;
    }

    pub fn warmBoard(s: *Shell) void {
        s.warmHost();
        const store = s.store orelse return;
        const rows = s.panel.board.warmFirstPage();
        s.retainRowsThumbnails(rows);
        if (!s.icons.worker_started) return;
        const px: u32 = @intFromFloat(@max(1, @ceil(metrics.icon_size * s.display_scale)));
        defer _ = s.scratch_arena.reset(.retain_capacity);
        for (rows) |*e| {
            if (e.kind != .image) continue;
            var key_buf: [32]u8 = undefined;
            const key = board_mod.thumbKey(&key_buf, e.id) orelse continue;
            if (s.icons.lookupImage(key) != null) continue;
            _ = s.scratch_arena.reset(.retain_capacity);
            const thumb = store.thumbnail(s.scratch_arena.allocator(), e.id);
            if (thumb.len > 0) _ = s.icons.decodeOrEnqueue(key, thumb, px, px, true);
        }
    }

    pub fn shouldSendSuggest(s: *const Shell, seq: u64) bool {
        return seq != 0 and seq == s.panel.pendingSuggestSeq();
    }

    pub fn receiveSuggestions(s: *Shell, seq: u64, query: []const u8, body: []const u8) Outcome {
        _ = s.scratch_arena.reset(.retain_capacity);
        defer _ = s.scratch_arena.reset(.retain_capacity);
        const items = search.parseSuggestions(s.scratch_arena.allocator(), body);
        return .{ .redraw = s.panel.receiveSuggestionsFor(seq, query, items) and !s.isHidden() };
    }

    pub fn captureTick(s: *Shell) Outcome {
        var out: Outcome = .{};
        const store = s.store orelse return out;
        const count = s.host.pasteboard_change_count(s.host.ctx);
        if (count == s.change_count) return out;

        const stored = blk: {
            _ = s.scratch_arena.reset(.retain_capacity);
            defer _ = s.scratch_arena.reset(.retain_capacity);
            const a = s.scratch_arena.allocator();
            const front = s.host.frontmost_app(s.host.ctx, a);
            const turn: CaptureTurn = .{
                .store = store,
                .arena = a,
                .app = .{ .bundle_id = front.bundle_id, .name = front.name },
                .now = s.host.clock.now(),
            };
            break :blk s.host.read_pasteboard(s.host.ctx, @ptrCast(@constCast(&turn)), CaptureTurn.run) catch |err| {
                if (!@import("builtin").is_test) std.log.err("clipboard capture: {s}", .{@errorName(err)});
                return out;
            };
        };
        s.change_count = count;
        if (!stored) return out;
        s.panel.board.list.markStale();
        if (s.isHidden() or s.panel.mode != .clipboard) {
            s.warmBoard();
            return out;
        }
        s.panel.refresh();
        _ = s.panel.board.warmFirstPage();
        s.syncBoardFirstPage();
        out.redraw = true;
        return out;
    }

    pub fn pruneClipboard(s: *Shell) Outcome {
        const store = s.store orelse return .{};
        store.prune(s.host.clock.now(), clipboard.retention_days) catch |err| {
            if (!@import("builtin").is_test) std.log.err("clipboard prune: {s}", .{@errorName(err)});
        };
        s.panel.board.list.markStale();
        if (s.isHidden() or s.panel.mode != .clipboard) {
            s.warmBoard();
            return .{};
        }
        s.panel.board.refresh(s.panel.field.text());
        _ = s.panel.board.warmFirstPage();
        s.syncBoardFirstPage();
        s.panel.forgetPresented();
        return .{ .redraw = true };
    }

    pub fn rebuildIndex(s: *Shell) Outcome {
        s.panel.catalog.rebuildIndex();
        return .{ .redraw = !s.isHidden() };
    }

    const CaptureTurn = struct {
        store: *clipboard.Store,
        arena: std.mem.Allocator,
        app: clipboard.App,
        now: f64,

        fn run(raw: ?*anyopaque, board: clipboard.Pasteboard) anyerror!bool {
            const turn: *const CaptureTurn = @ptrCast(@alignCast(raw));
            return turn.store.capture(turn.arena, board, turn.app, turn.now);
        }
    };

    fn applyBoardAction(s: *Shell, a: board_mod.Action, out: *Outcome) bool {
        switch (a) {
            .paste, .copy => |e| return s.writeEntry(e),
            .open => |url| out.action = .{ .open = url },
            .reveal => |path| out.action = .{ .reveal = path },
            .preview => |e| s.previewEntry(e),
            .actions => |e| if (!s.isHidden()) {
                _ = s.menu_arena.reset(.retain_capacity);
                out.actions_menu = e.dupe(s.menu_arena.allocator()) catch null;
            },
        }
        return true;
    }

    fn writeEntry(s: *Shell, e: clipboard.Entry) bool {
        _ = s.scratch_arena.reset(.retain_capacity);
        defer _ = s.scratch_arena.reset(.retain_capacity);
        const png: ?[]const u8 = if (e.kind == .image) blk: {
            const st = s.store orelse {
                s.panel.board.noteCopyFailure(e.id, "Image cannot be copied because clipboard storage is unavailable.");
                return false;
            };
            const bytes = st.image(s.scratch_arena.allocator(), e.id) orelse {
                s.panel.board.noteCopyFailure(e.id, "Image file is missing and cannot be copied.");
                return false;
            };
            if (bytes.len == 0) {
                s.panel.board.noteCopyFailure(e.id, "Image file is empty and cannot be copied.");
                return false;
            }
            break :blk bytes;
        } else null;
        if (!s.host.write_clipboard(s.host.ctx, e.kind, e.filePath() orelse e.text, png)) {
            s.panel.board.noteCopyFailure(
                e.id,
                if (e.kind == .image) "Image data is corrupt and cannot be copied." else "Entry could not be copied to the clipboard.",
            );
            return false;
        }
        s.panel.board.clearCopyFailure();
        // The marker keeps capture from storing it again; this keeps the count current.
        s.change_count = s.host.pasteboard_change_count(s.host.ctx);
        return true;
    }

    fn previewEntry(s: *Shell, e: clipboard.Entry) void {
        if (e.filePath()) |path| return s.host.preview_path(s.host.ctx, path);
        const st = s.store orelse return;
        _ = s.scratch_arena.reset(.retain_capacity);
        defer _ = s.scratch_arena.reset(.retain_capacity);
        const a = s.scratch_arena.allocator();
        const stored = st.image(a, e.id) orelse "";
        const thumb = if (stored.len == 0) st.thumbnail(a, e.id) else "";
        s.host.preview_image(s.host.ctx, s.gpa, e.id, stored, thumb);
    }

    fn runPresence(ctx: ?*anyopaque, e: presence.Effect) void {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        std.debug.assert(s.presence.effects.ctx == @as(?*anyopaque, s));
        const out = s.active_out;
        switch (e) {
            .note_paste_target => s.notePasteTarget(),
            .place => {},
            .open_search => {
                const was_board = s.panel.mode == .clipboard;
                s.syncRetention();
                s.panel.showSearch();
                s.panel.catalog.prefetchIndex();
                if (was_board) s.warmBoard();
            },
            .open_board => {
                s.syncRetention();
                s.panel.board.paste_target = if (s.paste_target.pid != 0 and s.host.can_deliver_paste(s.host.ctx)) s.paste_target.name else "";
                s.panel.showClipboard();
                s.syncBoardFirstPage();
            },
            .order_in_unseen => if (out) |o| {
                o.window = .{ .place_unseen = s.panelSize() };
            },
            .order_in_seen => if (out) |o| {
                o.window = .{ .place_seen = s.panelSize() };
            },
            .order_front => if (out) |o| {
                o.window = .{ .place_front = s.panelSize() };
            },
            .start_entrance_timer => if (out) |o| {
                o.entrance_timer = true;
            },
            .reveal => if (out) |o| {
                o.window = .reveal;
            },
            .hide_window => if (out) |o| {
                o.window = .hide;
            },
            .end_session => s.endSession(out),
            .deliver_paste => if (out) |o| {
                if (s.paste_target.pid != 0) {
                    o.paste = if (s.host.can_deliver_paste(s.host.ctx))
                        .{ .deliver = s.paste_target.pid }
                    else
                        .prompt_accessibility;
                }
            },
        }
    }

    fn syncRetention(s: *Shell) void {
        if (s.host.retention_seconds) |f| {
            s.panel.retention_seconds = f(s.host.ctx, panel_mod.default_retention_seconds);
        }
    }

    fn notePasteTarget(s: *Shell) void {
        _ = s.scratch_arena.reset(.retain_capacity);
        defer _ = s.scratch_arena.reset(.retain_capacity);
        const front = s.host.frontmost_app(s.host.ctx, s.scratch_arena.allocator());
        if (front.pid == 0 or front.pid == s.host.own_pid(s.host.ctx)) return;
        const bundle_id = if (front.bundle_id.len > 0) (s.gpa.dupe(u8, front.bundle_id) catch "") else "";
        const name = if (front.name.len > 0) (s.gpa.dupe(u8, front.name) catch {
            if (bundle_id.len > 0) s.gpa.free(bundle_id);
            return;
        }) else "";
        s.freePasteTarget();
        s.paste_target = .{ .pid = front.pid, .bundle_id = bundle_id, .name = name };
    }

    fn freePasteTarget(s: *Shell) void {
        if (s.paste_target.bundle_id.len > 0) s.gpa.free(s.paste_target.bundle_id);
        if (s.paste_target.name.len > 0) s.gpa.free(s.paste_target.name);
        s.paste_target = .{};
        s.panel.board.paste_target = "";
    }

    fn endSession(s: *Shell, out: ?*Outcome) void {
        if (out == null or out.?.action == .none) s.endSubmit();
        s.syncRetention();
        s.panel.hide();
        if (s.panel.nextExpiryMs() == null) {
            const release_caches = s.panel.retention_seconds <= 0;
            s.evictIdleSession(false, release_caches);
            if (!release_caches) s.prefetchFrequentIcons();
            s.warmBoard();
            if (out) |o| o.release_idle = true;
            return;
        }
        s.prefetchFrequentIcons();
        s.warmBoard();
        const ms = s.panel.armExpiry();
        if (out) |o| o.expiry_ms = ms;
    }

    fn evictIdleSession(s: *Shell, release_ephemeral: bool, release_caches: bool) void {
        s.panel.forgetPresented();
        s.clearIcons();
        s.panel.releaseIdle(release_ephemeral, release_caches);
        _ = s.scratch_arena.reset(.free_all);
        if (release_ephemeral) s.freePasteTarget();
    }

    pub fn releaseIdleArenas(s: *Shell) void {
        s.panel.releaseAction();
        _ = s.scratch_arena.reset(.free_all);
        s.freePasteTarget();
    }

    fn clearIcons(s: *Shell) void {
        s.icons.clear();
    }

    pub fn finishSubmit(s: *Shell) void {
        s.endSubmit();
    }

    fn endSubmit(s: *Shell) void {
        if (!s.submitting) return;
        s.submitting = false;
        mac.signpostEnd(.submit);
    }

    fn lastFrameValid(ctx: ?*anyopaque) bool {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        std.debug.assert(s.presence.effects.ctx == @as(?*anyopaque, s));
        return s.panel.lastFrameValid();
    }

    fn panelRequest(ctx: ?*anyopaque) void {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        std.debug.assert(s.panel.hooks.ctx == @as(?*anyopaque, s));
        if (s.panel.pending) |a| {
            const navigates = a == .hide or a == .show_search or a == .settings;
            if (!navigates and !s.submitting) {
                s.submitting = true;
                mac.signpostBegin(.submit);
            } else if (navigates) {
                s.endSubmit();
            }
        }
        s.host.on_request(s.host.ctx);
    }

    fn suggestHook(ctx: ?*anyopaque, seq: u64, query: []const u8) void {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        s.host.on_suggest(s.host.ctx, seq, query);
    }

    fn detailedDate(ctx: ?*anyopaque, secs: f64, arena: std.mem.Allocator) []const u8 {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        return s.host.detailed_date(s.host.ctx, secs, arena);
    }

    fn describeDate(ctx: ?*anyopaque, secs: i64, arena: std.mem.Allocator) []const u8 {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        return s.host.relative_date(s.host.ctx, secs, arena);
    }

    fn appIcon(ctx: ?*anyopaque, path: []const u8, kind: icons_mod.Kind) ?icons_mod.Image {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        return s.icons.lookupOrEnqueue(path, kind);
    }

    fn lookupImage(ctx: ?*anyopaque, key: []const u8) ?icons_mod.Image {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        return s.icons.lookupImage(key);
    }

    fn decodeImage(ctx: ?*anyopaque, key: []const u8, bytes: []const u8, max_w: u32, max_h: u32, keep_across_hide: bool) ?icons_mod.Image {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        return s.icons.decodeOrEnqueue(key, bytes, max_w, max_h, keep_across_hide);
    }

    fn imageFailed(ctx: ?*anyopaque, key: []const u8) bool {
        const s: *Shell = @ptrCast(@alignCast(ctx));
        return s.icons.imageFailed(key);
    }

    fn syncBoardFirstPage(s: *Shell) void {
        const l = &s.panel.board.list;
        if (l.stale or l.answered().len != 0) return;
        s.retainRowsThumbnails(l.rows);
    }

    fn retainRowsThumbnails(s: *Shell, rows: []const clipboard.Entry) void {
        var bufs: [board_mod.board_metrics.first_page_rows][32]u8 = undefined;
        var keys: [board_mod.board_metrics.first_page_rows][]const u8 = undefined;
        var n: usize = 0;
        const end = @min(rows.len, board_mod.board_metrics.first_page_rows);
        for (rows[0..end]) |e| {
            if (e.kind != .image) continue;
            const k = board_mod.thumbKey(&bufs[n], e.id) orelse continue;
            keys[n] = k;
            n += 1;
        }
        s.icons.retainFirstPage(keys[0..n]);
    }
};
