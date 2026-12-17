//! Nanospot on nanoui: a menu-bar agent with a search panel on ⌥Space and
//! the Full Disk Access grant flow, over the Zig core's file index.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const search = @import("search.zig");
const shell_mod = @import("shell.zig");
const permission = @import("permission.zig");
const mac = @import("mac.zig");
const clipboard = @import("clipboard.zig");
const chrome = @import("chrome.zig");
const presence = @import("presence.zig");
const settings_mod = @import("settings.zig");
const memory_probe = @import("memory_probe.zig");
const latency_probe = @import("latency_probe.zig");

const metrics = chrome.metrics;
const max_frame_decodes: u32 = (@FieldType(@FieldType(nanoui.Surface, "text"), "images"){ .gpa = gpa }).decodes_left;
const gpa = std.heap.c_allocator;
const clipboard_poll_ms = 500;
const suggest_debounce_ms = 150;
const resize_redraw_ms = 50;
const entrance_timeout_ms = 250;
const entrance_alpha = 0.01;
const compact_next_ms = 2000;
const compact_idle_ms = 60 * 60 * 1000;
const prune_ms = 60 * 60 * 1000;
const paste_poll_ms = 15;
const paste_settle_ms = 80;
const max_suggest_slots = 16;
const max_suggest_query_bytes = 256;

const AppShell = struct {
    const CompactJob = struct {
        app: *AppShell = undefined,
        images: []const u8 = "",
        job: clipboard.Compaction = undefined,
        avif_bytes: ?usize = null,
    };

    const SuggestSlot = struct {
        app: *AppShell = undefined,
        seq: u64 = 0,
        len: u16 = 0,
        in_use: bool = false,
        buf: [max_suggest_query_bytes]u8 = undefined,

        fn query(slot: *const SuggestSlot) []const u8 {
            return slot.buf[0..slot.len];
        }
    };

    app: *nanoui.App = undefined,
    catalog: search.Catalog,
    store: clipboard.Store = undefined,
    shell: shell_mod.Shell = undefined,
    panel_window: *nanoui.Window = undefined,
    grant: permission.Grant = .{},
    guide_window: ?*nanoui.Window = null,
    guide_icon: ?[]u8 = null,
    drag: ?*mac.FileDragSource = null,
    settings: settings_mod.Settings = .{},
    settings_window: ?*nanoui.Window = null,
    settings_flush_pending: std.atomic.Value(bool) = .init(false),
    compacting: bool = false,
    compact_job: CompactJob = .{},
    suggest_slots: [max_suggest_slots]SuggestSlot = @splat(.{}),
    suggest_next: usize = 0,
    pending_menu: ?clipboard.Entry = null,
    paste_timer_armed: bool = false,
    search_wake_pending: std.atomic.Value(bool) = .init(false),
    icons_wake_pending: std.atomic.Value(bool) = .init(false),
    panel_apply_pending: std.atomic.Value(bool) = .init(false),
    grant_flush_pending: std.atomic.Value(bool) = .init(false),
    memory_step: u32 = 0,
    latency: ?*latency_probe.State = null,
    latency_session: bool = false,
    /// The panel is faded out and waits for `orderOutFaded`.
    fade_pending: bool = false,
    /// Bench mode (`NANOSPOT_BENCH_SCREEN`, probe sessions only): the panel
    /// opens on this display and never takes the keyboard.
    bench_screen: ?usize = null,

    pub fn apply(s: *AppShell, out: shell_mod.Outcome) void {
        switch (out.window) {
            .none, .hide => {},
            else => if (s.fade_pending) {
                s.fade_pending = false;
                mac.finishFade(s.panel_window, false);
            },
        }
        switch (out.window) {
            .none => {},
            .place_unseen => |sz| {
                s.positionOnPointerScreen(sz);
                if (s.latency_session) latency_probe.Runner(AppShell).switchResized(s);
                mac.setAlpha(s.panel_window, entrance_alpha);
                mac.restoreGlyphAtlas(s.panel_window);
                s.showPanel();
                mac.drawBeforeOcclusionUpdate(s.panel_window);
                if (s.latency_session) latency_probe.Runner(AppShell).switchOrderedIn(s);
            },
            .place_seen => |sz| {
                s.positionOnPointerScreen(sz);
                if (s.latency_session) latency_probe.Runner(AppShell).switchResized(s);
                mac.setAlpha(s.panel_window, 1);
                mac.restoreGlyphAtlas(s.panel_window);
                s.showPanel();
                mac.drawBeforeOcclusionUpdate(s.panel_window);
                if (s.latency_session) latency_probe.Runner(AppShell).switchOrderedIn(s);
            },
            .place_front => |sz| {
                s.positionOnPointerScreen(sz);
                if (s.latency_session) latency_probe.Runner(AppShell).switchResized(s);
                mac.restoreGlyphAtlas(s.panel_window);
                s.showPanel();
                if (s.latency_session) latency_probe.Runner(AppShell).switchOrderedIn(s);
            },
            .reveal => mac.setAlpha(s.panel_window, 1),
            .resize => |sz| {
                s.resizeKeepingTop(sz.w, sz.h);
                if (s.latency_session) latency_probe.Runner(AppShell).switchResized(s);
            },
            .hide => {
                const t0 = if (s.latency_session) latency_probe.nowNs() else 0;
                mac.fadeOutWindow(s.panel_window);
                if (!s.fade_pending) nanoui.App.after(0, s, orderOutFaded);
                s.fade_pending = true;
                if (s.latency_session) latency_probe.Runner(AppShell).hidden(s, t0);
            },
        }
        switch (out.action) {
            .none => {},
            .open => |target| {
                s.shell.host.open(s.shell.host.ctx, target);
                s.shell.finishSubmit();
            },
            .reveal => |path| {
                s.shell.host.reveal(s.shell.host.ctx, path);
                s.shell.finishSubmit();
            },
        }
        switch (out.paste) {
            .none => {},
            .prompt_accessibility => mac.promptAccessibility(),
            .deliver => |pid| s.beginPaste(pid),
        }
        if (out.release_idle) {
            s.releaseIdle();
            nanoui.App.after(20, s, releaseIdleSettled);
        }
        if (out.entrance_timer) nanoui.App.after(entrance_timeout_ms, s, entranceTimedOut);
        if (out.expiry_ms) |ms| nanoui.App.after(ms, s, expireRetention);
        if (out.actions_menu) |e| {
            s.pending_menu = e;
            nanoui.App.after(0, s, openActionsMenu);
        }
        if (out.redraw) s.panel_window.redraw();
        if (out.open_settings) s.showSettings();
    }

    fn showSettings(s: *AppShell) void {
        s.settings.login = mac.loginItem();
        s.settings.full_disk_access = mac.fullDiskAccessGranted();
        s.settings.accessibility = mac.canDeliverPaste();
        const w = s.ensureSettingsWindow() orelse return;
        if (!w.isVisible()) {
            const f = mac.frameOf(w);
            mac.setFrameOrigin(w, settings_mod.centredFrame(mac.pointerScreenVisibleFrame(), f.w, f.h));
        }
        w.focus();
        w.redraw();
    }

    fn ensureSettingsWindow(s: *AppShell) ?*nanoui.Window {
        if (s.settings_window) |w| return w;
        s.settings.ctx = s;
        s.settings.on_request = onSettingsRequest;
        const w = s.app.newWindow(.{
            .title = "Nanospot Settings",
            .width = settings_mod.metrics.window_w,
            .height = settings_mod.metrics.window_h,
            .min_width = settings_mod.metrics.window_w,
            .min_height = settings_mod.metrics.window_h,
            .resizable = false,
            .visible = false,
            .should_close = .{ .ctx = s, .func = settingsShouldClose },
            .on_key = .{ .ctx = s, .func = settingsKeyChanged },
            .content = .{ .view = s.settings.view() },
        }) catch |err| {
            std.log.err("settings window: {s}", .{@errorName(err)});
            return null;
        };
        s.settings_window = w;
        return w;
    }

    fn settingsShouldClose(ctx: *anyopaque, _: *nanoui.Window) bool {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.hideSettings();
        return false;
    }

    fn settingsKeyChanged(ctx: *anyopaque, w: *nanoui.Window) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!w.isFocused()) return;
        const login = mac.loginItem();
        const fda = mac.fullDiskAccessGranted();
        const ax = mac.canDeliverPaste();
        if (login == s.settings.login and fda == s.settings.full_disk_access and ax == s.settings.accessibility) return;
        if (login != s.settings.login) {
            s.settings.login = login;
            s.settings.setLoginError(null);
        }
        s.settings.full_disk_access = fda;
        s.settings.accessibility = ax;
        w.redraw();
    }

    fn hideSettings(s: *AppShell) void {
        const w = s.settings_window orelse return;
        w.hide();
        const guiding = if (s.guide_window) |gw| gw.isVisible() else false;
        if (!guiding and s.shell.isHidden()) mac.yieldFocus(s.app.nsapp);
    }

    fn onSettingsRequest(ctx: ?*anyopaque) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!s.settings_flush_pending.swap(true, .acq_rel)) objc.dispatchMain(ctx, flushSettings);
    }

    fn flushSettings(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.settings_flush_pending.store(false, .release);
        const request = s.settings.takePending() orelse return;
        std.debug.assert(s.settings_window != null);
        std.debug.assert(s.settings.pending == null);
        switch (request) {
            .toggle_open_at_login => {
                const was = s.settings.login;
                const res = mac.setOpenAtLogin(!was.isWanted());
                s.settings.login = res.status;
                s.settings.setLoginError(res.errMsg());
                if (s.settings.login != .unavailable and res.errMsg() == null) storeFlag(settings_mod.open_at_login_key, s.settings.login.isWanted());
            },
            .toggle_web_suggestions => {
                const was = s.settings.web_suggestions;
                s.settings.web_suggestions = !was;
                s.shell.panel.setWebSuggestionsEnabled(s.settings.web_suggestions);
                std.debug.assert(s.settings.web_suggestions != was);
                storeFlag(settings_mod.web_suggestions_key, s.settings.web_suggestions);
            },
            .open_login_items => mac.openLoginItemsSettings(),
            .update_search_hotkey => s.applyHotKey(.search, settings_mod.search_hotkey_key, s.settings.search_hotkey),
            .update_clipboard_hotkey => s.applyHotKey(.clipboard, settings_mod.clipboard_hotkey_key, s.settings.clipboard_hotkey),
            .reset_hotkeys => {
                s.applyHotKey(.search, settings_mod.search_hotkey_key, s.settings.search_hotkey);
                s.applyHotKey(.clipboard, settings_mod.clipboard_hotkey_key, s.settings.clipboard_hotkey);
            },
            .grant_full_disk_access => {
                const granted = mac.fullDiskAccessGranted();
                s.settings.full_disk_access = granted;
                s.applyGrant(s.grant.begin(granted));
            },
            .open_full_disk_access_settings => mac.openFullDiskAccessSettings(),
            .prompt_accessibility => mac.promptAccessibility(),
            .close => s.hideSettings(),
        }
        if (s.settings_window) |w| w.redraw();
    }

    fn applyHotKey(s: *AppShell, which: mac.HotKey, kv_key: []const u8, binding: settings_mod.HotKeyBinding) void {
        const slot: settings_mod.HotKeySlot = switch (which) {
            .search => .search,
            .clipboard => .clipboard,
        };
        if (mac.registerHotKey(which, binding)) {
            s.settings.setHotkeyConflict(slot, null);
            storeHotKey(kv_key, binding);
        } else {
            setHotKeyConflictMessage(&s.settings, slot, binding);
        }
    }

    fn traySearch(s: *AppShell, _: *nanoui.menu.Item) void {
        s.apply(s.shell.hotKey(.search, false));
    }

    fn trayClipboard(s: *AppShell, _: *nanoui.menu.Item) void {
        s.apply(s.shell.hotKey(.clipboard, false));
    }

    fn traySettings(s: *AppShell, _: *nanoui.menu.Item) void {
        s.showSettings();
    }

    fn orderOutFaded(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx.?));
        if (!s.fade_pending) return;
        s.fade_pending = false;
        mac.finishFade(s.panel_window, true);
    }

    fn beginPaste(s: *AppShell, pid: i32) void {
        if (pid <= 0 or !mac.activateProcess(pid)) {
            std.log.err("paste: ⌘V not delivered to pid {d}", .{pid});
            s.shell.paste.cancel();
            return;
        }
        s.runPasteStep(pid, s.shell.paste.begin(pid, mac.isProcessActive(pid)));
    }

    fn pasteStep(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.paste_timer_armed = false;
        const pid = s.shell.paste.pendingPid() orelse return;
        s.runPasteStep(pid, s.shell.paste.step(mac.isProcessActive(pid)));
    }

    fn runPasteStep(s: *AppShell, pid: i32, next: shell_mod.PasteDelivery.Step) void {
        switch (next) {
            .none => {},
            .fail => std.log.err("paste: ⌘V not delivered to pid {d}", .{pid}),
            .poll => s.armPasteTimer(paste_poll_ms),
            .settle => s.armPasteTimer(paste_settle_ms),
            .post => if (!mac.postPasteKeystroke()) {
                std.log.err("paste: ⌘V not delivered to pid {d}", .{pid});
            },
        }
    }

    fn armPasteTimer(s: *AppShell, ms: u32) void {
        if (s.paste_timer_armed) return;
        s.paste_timer_armed = true;
        nanoui.App.after(ms, s, pasteStep);
    }

    fn hotKey(ctx: ?*anyopaque, which: mac.HotKey) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.apply(s.shell.hotKey(which, s.panel_window.isFocused()));
    }

    fn reopened(ctx: ?*anyopaque) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.apply(s.shell.reopened());
    }

    fn launched(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        mac.handleReopen(s, reopened);
        s.apply(s.shell.launched(s.grant.isGuiding()));
    }

    /// In the frame's own transaction: alpha and pixels land together.
    fn afterFrame(ctx: ?*anyopaque, surface: *nanoui.Surface) bool {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        mac.keepLinkAtDisplayRate(&surface.ctx);
        const presenting = surface.renderer.given_drawable != null;
        const decodes: u32 = max_frame_decodes -| surface.text.images.decodes_left;
        if (s.latency_session) latency_probe.Runner(AppShell).frame(s, surface, presenting, decodes);
        const out = s.shell.framePresented(presenting);
        if (out.retry_frame) surface.ctx.changed = true;
        if (out.reveal) mac.setAlpha(s.panel_window, 1);
        return out.reveal;
    }

    fn searchWake(ctx: ?*anyopaque) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!s.search_wake_pending.swap(true, .acq_rel)) objc.dispatchMain(ctx, searchLanded);
    }

    fn searchLanded(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.search_wake_pending.store(false, .release);
        s.apply(s.shell.pollSearch());
    }

    fn iconsWake(ctx: ?*anyopaque) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!s.icons_wake_pending.swap(true, .acq_rel)) objc.dispatchMain(ctx, iconsLanded);
    }

    fn iconsLanded(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.icons_wake_pending.store(false, .release);
        s.apply(s.shell.pollIcons());
    }

    fn entranceTimedOut(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.apply(s.shell.entranceTimedOut());
    }

    fn expireRetention(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.apply(s.shell.expireRetention());
    }

    fn panelKeyChanged(ctx: *anyopaque, w: *nanoui.Window) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!w.isFocused() and !s.latency_session) s.apply(s.shell.focusLost(mac.previewVisible()));
    }

    fn onRequest(ctx: ?*anyopaque) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!s.panel_apply_pending.swap(true, .acq_rel)) objc.dispatchMain(ctx, applyPanel);
    }

    fn applyPanel(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.panel_apply_pending.store(false, .release);
        if (s.latency_session) latency_probe.Runner(AppShell).applyBegin(s);
        s.apply(s.shell.applyPending());
        if (s.latency_session) latency_probe.Runner(AppShell).applyEnd(s);
    }

    fn timedOpen(ctx: ?*anyopaque, target: []const u8) void {
        timedHostAction(ctx, target, mac.open);
    }

    fn timedReveal(ctx: ?*anyopaque, path: []const u8) void {
        timedHostAction(ctx, path, mac.reveal);
    }

    fn timedHostAction(ctx: ?*anyopaque, target: []const u8, comptime run: *const fn ([]const u8) void) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        const t0 = latency_probe.nowNs();
        run(target);
        latency_probe.Runner(AppShell).actionHanded(s, t0, latency_probe.nowNs());
    }

    fn positionOnPointerScreen(s: *AppShell, sz: shell_mod.Size) void {
        const bench = if (s.bench_screen) |i| mac.screenVisibleFrame(i) else null;
        const screen = bench orelse mac.pointerScreenVisibleFrame();
        const want = presence.panelFrame(screen, sz.w, sz.h);
        if (presence.sameFrame(mac.frameOf(s.panel_window), want)) return;
        mac.setFrame(s.panel_window, want);
    }

    fn showPanel(s: *AppShell) void {
        if (s.bench_screen != null) mac.showWithoutFocus(s.panel_window) else s.panel_window.show();
    }

    /// Keeps the top edge and the horizontal centre where they are.
    fn resizeKeepingTop(s: *AppShell, w: f32, h: f32) void {
        const f = mac.frameOf(s.panel_window);
        if (@abs(f.h - h) < 0.5 and @abs(f.w - w) < 0.5) return;
        const t0 = if (s.latency_session) latency_probe.nowNs() else 0;
        const top = f.y + f.h;
        const mid = f.x + f.w / 2;
        s.panel_window.setSize(w, h);
        mac.setFrameOrigin(s.panel_window, .{ .x = mid - w / 2, .y = top - h, .w = w, .h = h });
        nanoui.App.after(resize_redraw_ms, s, redrawPanel);
        if (s.latency_session) latency_probe.Runner(AppShell).resized(s, t0, latency_probe.nowNs());
    }

    fn redrawPanel(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (s.latency_session) latency_probe.Runner(AppShell).resizeRedrawFired(s);
        if (!s.shell.isHidden()) s.panel_window.redraw();
    }

    fn releaseIdle(s: *AppShell) void {
        s.shell.releaseIdleArenas();
        mac.releaseSurface(s.panel_window);
        if (s.guide_window) |gw| if (!gw.isVisible()) mac.releaseSurface(gw);
        s.store.releaseMemory();
        mac.releaseFreedMemory();
    }

    fn releaseIdleSettled(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (s.shell.isHidden() and s.shell.panel.nextExpiryMs() == null) s.releaseIdle();
    }

    fn openActionsMenu(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        const e = s.pending_menu orelse return;
        s.pending_menu = null;
        if (s.shell.isHidden()) return;
        s.actionsMenu(e);
    }

    fn actionsMenu(s: *AppShell, e: clipboard.Entry) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const items = s.shell.boardMenuItems(arena.allocator(), e);
        const f = mac.frameOf(s.panel_window);
        const at = [2]f64{ f.w - metrics.well_inset - 110, f.h - metrics.well_inset - metrics.footer_height };
        const idx = mac.popUpMenu(s.panel_window, &items, at) orelse return;
        const choice = shell_mod.BoardMenuChoice.fromIndex(idx) orelse return;
        s.apply(s.shell.applyBoardMenu(e, choice));
    }

    fn captureTick(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        defer nanoui.App.after(clipboard_poll_ms, s, captureTick);
        s.apply(s.shell.captureTick());
    }

    fn compactTick(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!s.shell.isHidden() or s.compacting) return nanoui.App.after(compact_next_ms, s, compactTick);
        const job = s.store.nextCompaction(clipboard.wallClock()) orelse return nanoui.App.after(compact_idle_ms, s, compactTick);
        s.compact_job = .{ .app = s, .images = s.store.images, .job = job, .avif_bytes = null };
        s.compacting = true;
        const th = std.Thread.spawn(.{}, compactWorker, .{&s.compact_job}) catch |err| {
            s.compacting = false;
            std.log.err("clipboard compaction: no worker thread: {s}", .{@errorName(err)});
            return nanoui.App.after(compact_idle_ms, s, compactTick);
        };
        th.detach();
    }

    fn compactWorker(state: *CompactJob) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        state.avif_bytes = clipboard.recompress(state.images, arena.allocator(), state.job, mac.compactImage);
        objc.dispatchMain(state, compactionLanded);
    }

    fn compactionLanded(ctx: ?*anyopaque) callconv(.c) void {
        const state: *CompactJob = @ptrCast(@alignCast(ctx));
        const s = state.app;
        std.debug.assert(state == &s.compact_job);
        const job = state.job;
        const avif_bytes = state.avif_bytes;
        s.compacting = false;
        s.store.finishCompaction(job, avif_bytes);
        nanoui.App.after(compact_next_ms, s, compactTick);
    }

    fn pruneTick(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        defer nanoui.App.after(prune_ms, s, pruneTick);
        s.apply(s.shell.pruneClipboard());
    }

    fn onSuggest(ctx: ?*anyopaque, seq: u64, query: []const u8) void {
        if (seq == 0 or query.len == 0 or query.len > max_suggest_query_bytes) return;
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        var found: ?*SuggestSlot = null;
        for (0..max_suggest_slots) |offset| {
            const idx = (s.suggest_next + offset) % max_suggest_slots;
            if (!s.suggest_slots[idx].in_use) {
                found = &s.suggest_slots[idx];
                s.suggest_next = (idx + 1) % max_suggest_slots;
                break;
            }
        }
        const slot = found orelse return;
        slot.app = s;
        slot.seq = seq;
        slot.len = @intCast(query.len);
        slot.in_use = true;
        @memcpy(slot.buf[0..query.len], query);
        nanoui.App.after(suggest_debounce_ms, slot, sendSuggest);
    }

    fn sendSuggest(ctx: ?*anyopaque) callconv(.c) void {
        const slot: *SuggestSlot = @ptrCast(@alignCast(ctx));
        const s = slot.app;
        if (!s.shell.shouldSendSuggest(slot.seq)) {
            slot.in_use = false;
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const url = search.webSuggestUrl(arena.allocator(), std.mem.trim(u8, slot.query(), " \t\r\n")) catch {
            slot.in_use = false;
            return;
        };
        nanoui.http.fetch(gpa, .{ .url = url }, slot, receiveSuggest);
    }

    fn receiveSuggest(slot: *SuggestSlot, res: nanoui.http.Response) void {
        defer slot.in_use = false;
        if (res.err.len > 0 or res.status != 200) return;
        const s = slot.app;
        s.apply(s.shell.receiveSuggestions(slot.seq, slot.query(), res.body));
    }

    fn ensureGuideWindow(s: *AppShell) ?*nanoui.Window {
        if (s.guide_window) |w| return w;
        if (s.guide_icon == null) {
            s.guide_icon = mac.iconPng(gpa, mac.bundlePath(), permission.metrics.app_icon_size * 2);
            s.grant.icon_png = s.guide_icon;
        }
        const w = s.app.newWindow(.{
            .title = "Full Disk Access",
            .width = permission.panel_w,
            .height = permission.panel_h,
            .decorations = false,
            .resizable = false,
            .kind = .panel,
            .non_activating = true,
            .all_spaces = true,
            .skip_taskbar = true,
            .visible = false,
            .content = .{ .view = s.grant.view() },
        }) catch |err| {
            std.log.err("guide window: {s}", .{@errorName(err)});
            return null;
        };
        if (mac.installSlab(w, permission.metrics.radius, .floating, .regular)) |guide_host| {
            s.drag = mac.FileDragSource.create(guide_host, mac.bundlePath());
        }
        s.guide_window = w;
        return w;
    }

    fn applyGrant(s: *AppShell, out: permission.Outcome) void {
        if (out.open_settings) mac.openFullDiskAccessSettings();
        switch (out.window) {
            .keep => {},
            .show => |r| if (s.ensureGuideWindow()) |gw| {
                mac.setFrameOrigin(gw, r);
                mac.restoreGlyphAtlas(gw);
                mac.orderFrontRegardless(gw);
                mac.drawBeforeOcclusionUpdate(gw);
                gw.redraw();
            },
            .move => |r| if (s.guide_window) |gw| mac.setFrameOrigin(gw, r),
            .redraw => if (s.guide_window) |gw| gw.redraw(),
            .hide => if (s.guide_window) |gw| gw.hide(),
        }
        if (out.drag.rect()) |r| if (s.drag) |d| d.place(r);
        if (out.poll_ms) |ms| nanoui.App.after(ms, s, grantPoll);
        if (out.linger_ms) |ms| nanoui.App.after(ms, s, grantLinger);
        if (out.rebuild_index) s.apply(s.shell.rebuildIndex());
    }

    fn grantAnchors(ctx: ?*anyopaque) permission.Anchors {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        return .{
            .settings = mac.systemSettingsWindow(),
            .parent = if (s.panel_window.isVisible()) mac.frameOf(s.panel_window) else null,
            .screen = mac.mainScreenVisibleFrame(),
        };
    }

    fn onGrantRequest(ctx: ?*anyopaque) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        if (!s.grant_flush_pending.swap(true, .acq_rel)) objc.dispatchMain(ctx, flushGrant);
    }

    fn flushGrant(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.grant_flush_pending.store(false, .release);
        s.applyGrant(s.grant.applyPending());
    }

    fn grantPoll(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.applyGrant(s.grant.poll(mac.fullDiskAccessGranted()));
    }

    fn grantLinger(ctx: ?*anyopaque) callconv(.c) void {
        const s: *AppShell = @ptrCast(@alignCast(ctx));
        s.applyGrant(s.grant.lingerTimedOut());
    }
};

const StartupTimings = struct {
    index_open_ns: u64,
    app_scan_ns: u64,
    clipboard_open_ns: u64,
};

fn openCatalogAndStore(
    shell: *AppShell,
    io: std.Io,
    home: []const u8,
    support: []const u8,
    images_path: []const u8,
    scratch_images: []const u8,
    headless: bool,
) !StartupTimings {
    const index_path = try std.fs.path.joinZ(gpa, &.{ support, "names.flix" });
    defer gpa.free(index_path);

    const t_index0 = latency_probe.nowNs();
    try shell.catalog.openIndex(index_path, home);
    const index_open_ns = latency_probe.nowNs() -| t_index0;

    const t_apps0 = latency_probe.nowNs();
    for (search.app_folders) |f| try search.scanApps(&shell.catalog, io, f);
    const user_apps = try std.fs.path.join(gpa, &.{ home, "Applications" });
    defer gpa.free(user_apps);
    try search.scanApps(&shell.catalog, io, user_apps);
    const app_scan_ns = latency_probe.nowNs() -| t_apps0;

    const store_path = try std.fs.path.joinZ(gpa, &.{ support, "clipboard.sqlite3" });
    defer gpa.free(store_path);

    const t_clip_open0 = latency_probe.nowNs();
    shell.store = if (headless)
        try clipboard.Store.open(":memory:", scratch_images)
    else
        clipboard.Store.open(store_path, images_path) catch |err| fallback: {
            std.log.err("clipboard history: {s} at {s}; keeping this session's in memory", .{ @errorName(err), store_path });
            break :fallback try clipboard.Store.open(":memory:", scratch_images);
        };
    std.debug.assert(shell.store.images.len > 0);
    return .{
        .index_open_ns = index_open_ns,
        .app_scan_ns = app_scan_ns,
        .clipboard_open_ns = latency_probe.nowNs() -| t_clip_open0,
    };
}

fn openPanelWindow(
    shell: *AppShell,
    app: *nanoui.App,
    frame_latency_override: ?f32,
) !u64 {
    const initial_height: f32 = if (app.flags.snapshot != null and app.flags.script.len > 0)
        metrics.expanded_height
    else
        metrics.search_height;
    const t_panel0 = latency_probe.nowNs();
    shell.panel_window = try app.newWindow(.{
        .title = "Nanospot",
        .width = metrics.width,
        .height = initial_height,
        .min_height = metrics.search_height,
        .decorations = false,
        .resizable = false,
        .kind = .panel,
        .non_activating = true,
        .all_spaces = true,
        .skip_taskbar = true,
        .visible = false,
        .on_key = .{ .ctx = shell, .func = AppShell.panelKeyChanged },
        .content = .{ .view = shell.shell.view() },
    });
    _ = mac.installSlab(shell.panel_window, metrics.corner_radius, .status, .clear);
    if (shell.panel_window.surface) |surface| {
        surface.after_frame = AppShell.afterFrame;
        surface.after_frame_ctx = shell;
        shell.shell.display_scale = @max(1, surface.scale);
        if (shell.latency) |lat| latency_probe.configureDisplayLink(lat, surface, frame_latency_override);
    }
    return latency_probe.nowNs() -| t_panel0;
}

pub fn main(init: std.process.Init) !void {
    const t_launch0 = latency_probe.nowNs();
    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const support = try std.fs.path.join(gpa, &.{ home, "Library/Application Support/Nanospot" });
    defer gpa.free(support);
    try std.Io.Dir.cwd().createDirPath(init.io, support);
    const images_path = try std.fs.path.join(gpa, &.{ support, "clipboard-images" });
    defer gpa.free(images_path);

    const t_app_init0 = latency_probe.nowNs();
    const app = try nanoui.App.create(init, .{ .name = "Nanospot", .quit_on_last_window_closed = false });
    defer app.destroy();
    mac.becomeAccessory(app.nsapp);
    const app_init_ns = latency_probe.nowNs() -| t_app_init0;
    // Snapshots and hidden runs draw the panel and touch nothing else: no
    // hotkey, no System Settings, no scan of the home folder, no history on disk.
    const headless = app.flags.hidden or app.flags.snapshot != null;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const memory_session = memory_probe.hasFlag(args, memory_probe.session_flag);
    const memory_seed = memory_probe.hasFlag(args, memory_probe.seed_flag);
    const latency_session = memory_probe.hasFlag(args, latency_probe.session_flag);
    const latency_rounds = if (latency_session) latency_probe.resolveRoundsOrExit() else latency_probe.default_rounds;
    const frame_latency_override = if (latency_session) latency_probe.resolveFrameLatencyOrExit() else null;

    const shell = try gpa.create(AppShell);
    defer gpa.destroy(shell);
    shell.* = .{
        .app = app,
        .catalog = .{ .gpa = gpa },
        .latency_session = latency_session,
        .bench_screen = if (latency_session or memory_session) latency_probe.resolveBenchScreenOrExit() else null,
    };
    if (latency_session) {
        const lat = try gpa.create(latency_probe.State);
        lat.initInPlace(latency_rounds, memory_probe.hasFlag(args, latency_probe.open_flag));
        shell.latency = lat;
    }
    defer if (shell.latency) |lat| gpa.destroy(lat);
    defer shell.catalog.deinit();
    defer if (shell.guide_icon) |p| gpa.free(p);

    const tmp = std.mem.trimEnd(u8, std.mem.span(std.c.getenv("TMPDIR") orelse "/tmp"), "/");
    const scratch_images = try std.fmt.allocPrint(gpa, "{s}/nanospot-{d}-images", .{ tmp, std.c.getpid() });
    defer gpa.free(scratch_images);
    defer std.Io.Dir.cwd().deleteTree(init.io, scratch_images) catch {};

    const startup = try openCatalogAndStore(shell, init.io, home, support, images_path, scratch_images, headless);
    defer shell.store.close();
    if (memory_seed) return memory_probe.seedMemoryHistory(gpa, &shell.store);

    var host = shell_mod.macHost(shell, AppShell.onRequest, if (headless) shell_mod.noSuggest else AppShell.onSuggest);
    if (latency_session) {
        host.open = AppShell.timedOpen;
        host.reveal = AppShell.timedReveal;
    }
    shell.shell.init(gpa, &shell.catalog, &shell.store, host);
    defer shell.shell.deinit();
    configureShellWorkers(shell, init.io, headless);

    const panel_window_ns = try openPanelWindow(shell, app, frame_latency_override);
    shell.grant = .{ .read_anchors = AppShell.grantAnchors, .on_request = AppShell.onGrantRequest, .ctx = shell };
    const hotkeys_ns = try startInteractiveSession(shell, headless, memory_session, latency_session);
    recordLaunchTimings(shell, app_init_ns, startup, panel_window_ns, hotkeys_ns, latency_probe.nowNs() -| t_launch0);
    try app.run();
    std.debug.assert(headless);
}

fn configureShellWorkers(shell: *AppShell, io: std.Io, headless: bool) void {
    if (!headless) {
        shell.catalog.startWorker(io, .{ .ctx = shell, .wake = AppShell.searchWake });
        shell.catalog.watchFiles();
        shell.shell.startIconWorker(io, .{ .ctx = shell, .wake = AppShell.iconsWake });
        shell.shell.prefetchFrequentIcons();
        // The first ⌥⇧C after launch read the board cold: 14-19 ms in round 0
        // of the latency session, 11 us after (#173). warmBoard also warms the host.
        shell.shell.warmBoard();
    }
    if (readFlag(settings_mod.web_suggestions_key) == false) {
        shell.settings.web_suggestions = false;
        shell.shell.panel.setWebSuggestionsEnabled(false);
    }
}

fn readFlag(key: []const u8) ?bool {
    const v = nanoui.kv.standard().get(gpa, key) catch return null;
    defer if (v) |b| gpa.free(b);
    return settings_mod.storedFlag(v);
}

fn storeFlag(key: []const u8, on: bool) void {
    nanoui.kv.standard().set(key, settings_mod.flagValue(on)) catch |err| std.log.err("settings: {s} not saved: {s}", .{ key, @errorName(err) });
}

fn readHotKey(key: []const u8) ?settings_mod.HotKeyBinding {
    const v = nanoui.kv.standard().get(gpa, key) catch return null;
    defer if (v) |b| gpa.free(b);
    return settings_mod.HotKeyBinding.parseStored(v);
}

fn storeHotKey(key: []const u8, binding: settings_mod.HotKeyBinding) void {
    var buf: [32]u8 = undefined;
    const encoded = binding.formatStored(&buf);
    if (encoded.len == 0) return;
    nanoui.kv.standard().set(key, encoded) catch |err| std.log.err("settings: {s} not saved: {s}", .{ key, @errorName(err) });
}

fn setHotKeyConflictMessage(s: *settings_mod.Settings, slot: settings_mod.HotKeySlot, binding: settings_mod.HotKeyBinding) void {
    var key_buf: [32]u8 = undefined;
    var msg_buf: [settings_mod.max_message_bytes]u8 = undefined;
    const display = binding.formatDisplay(&key_buf);
    const msg = std.fmt.bufPrint(&msg_buf, "{s} is already in use by another app.", .{display}) catch "Shortcut is already in use by another app.";
    s.setHotkeyConflict(slot, msg);
}

fn applyOpenAtLoginDefault(shell: *AppShell) void {
    const stored = readFlag(settings_mod.open_at_login_key);
    shell.settings.login = mac.loginItem();
    const installed = settings_mod.isInstalledBundle(mac.bundlePath());
    if (!installed) return;
    if (settings_mod.registersAtLaunch(stored, shell.settings.login, installed)) {
        const res = mac.setOpenAtLogin(true);
        shell.settings.login = res.status;
        shell.settings.setLoginError(res.errMsg());
    }
    if (stored == null and shell.settings.login != .unavailable) storeFlag(settings_mod.open_at_login_key, shell.settings.login.isWanted());
}

fn addTray(shell: *AppShell) void {
    const Click = nanoui.menu.Click;
    _ = shell.app.newTray(.{
        .symbol = "magnifyingglass",
        .tooltip = "Nanospot",
        .menu = &.{
            .{ .label = "Search Files and Apps", .click = Click.of(shell, AppShell.traySearch) },
            .{ .label = "Clipboard History", .click = Click.of(shell, AppShell.trayClipboard) },
            nanoui.MenuItem.separator,
            .{ .label = "Settings\u{2026}", .click = Click.of(shell, AppShell.traySettings) },
        },
    }) catch |err| std.log.err("menu bar item: {s}", .{@errorName(err)});
}

fn recordLaunchTimings(
    shell: *AppShell,
    app_init_ns: u64,
    startup: StartupTimings,
    panel_window_ns: u64,
    hotkeys_ns: u64,
    total_ns: u64,
) void {
    const lat = shell.latency orelse return;
    lat.index_entries = if (shell.catalog.files) |*fi| if (fi.view()) |v| v.count() else 0 else 0;
    lat.launch = .{
        .app_init_ns = app_init_ns,
        .index_open_ns = startup.index_open_ns,
        .app_scan_ns = startup.app_scan_ns,
        .clipboard_open_ns = startup.clipboard_open_ns,
        .panel_window_ns = panel_window_ns,
        .hotkeys_ns = hotkeys_ns,
        .total_ns = total_ns,
    };
}

fn startInteractiveSession(shell: *AppShell, headless: bool, memory_session: bool, latency_session: bool) !u64 {
    if (headless) return 0;
    if (readHotKey(settings_mod.search_hotkey_key)) |b| shell.settings.search_hotkey = b;
    if (readHotKey(settings_mod.clipboard_hotkey_key)) |b| shell.settings.clipboard_hotkey = b;
    const t_hotkeys0 = latency_probe.nowNs();
    const hk_status = try mac.registerHotKeys(shell, AppShell.hotKey, shell.settings.search_hotkey, shell.settings.clipboard_hotkey);
    const hotkeys_ns = latency_probe.nowNs() -| t_hotkeys0;
    if (!hk_status.search_ok) setHotKeyConflictMessage(&shell.settings, .search, shell.settings.search_hotkey);
    if (!hk_status.clipboard_ok) setHotKeyConflictMessage(&shell.settings, .clipboard, shell.settings.clipboard_hotkey);
    shell.shell.syncPasteboardCount();
    nanoui.App.after(clipboard_poll_ms, shell, AppShell.captureTick);
    nanoui.App.after(compact_next_ms, shell, AppShell.compactTick);
    nanoui.App.after(prune_ms, shell, AppShell.pruneTick);
    if (memory_session) {
        nanoui.App.after(0, shell, memory_probe.Runner(AppShell).launched);
    } else if (latency_session) {
        nanoui.App.after(0, shell, latency_probe.Runner(AppShell).launched);
    } else {
        applyOpenAtLoginDefault(shell);
        addTray(shell);
        shell.applyGrant(shell.grant.begin(mac.fullDiskAccessGranted()));
        nanoui.App.after(0, shell, AppShell.launched);
    }
    return hotkeys_ns;
}
