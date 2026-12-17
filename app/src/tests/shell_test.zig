//! Windowless Shell controller tests: Presence/Panel choreography, ⌘K nested
//! run-loop safety, Clipboard Capture error retry, Session Retention expiry,
//! and icon/paste-target ownership.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const search = @import("../search.zig");
const shell_mod = @import("../shell.zig");
const board_mod = @import("../board.zig");
const chrome = @import("../chrome.zig");
const icons_mod = @import("../icons.zig");
const h = @import("helpers.zig");
const t = std.testing;

const HostSpy = h.HostSpy;
const ShellFixture = h.ShellFixture;

test "⌘K menu pins and deletes the opened Clipboard Entry across nested-run-loop captures and skips redraw when hidden" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;

    _ = try f.store.add(.{ .text = "chosen entry" }, "com.apple.Notes", "Notes", 900);
    sh.syncPasteboardCount();

    const open_out = sh.hotKey(.clipboard, false);
    try t.expect(open_out.window == .place_unseen);
    try t.expectEqualStrings("Safari", sh.panel.board.paste_target);

    const chosen = sh.panel.board.list.selection().?;
    try t.expectEqualStrings("chosen entry", chosen.text);
    sh.panel.ask(.{ .clipboard = .{ .actions = chosen } });
    const pending_out = sh.applyPending();
    const menu_entry = pending_out.actions_menu orelse return error.ExpectedActionsMenu;
    try t.expectEqual(chosen.id, menu_entry.id);

    // Simulate a 500 ms capture tick landing while NSMenu's nested run loop is open:
    // the new copy lands at index 0 and shifts `chosen entry` down to index 1.
    f.spy.clock.advance(5);
    f.spy.change_count = 2;
    f.spy.clip_text = "nested run-loop copy";
    const cap_out = sh.captureTick();
    try t.expect(cap_out.redraw);
    try t.expectEqualStrings("nested run-loop copy", sh.panel.board.list.visible[0].text);
    try t.expectEqual(@as(usize, 1), sh.panel.board.list.selected);
    // Selection moves to index 0 (`nested run-loop copy`), away from `menu_entry`.
    sh.panel.board.list.move(false);
    try t.expectEqualStrings("nested run-loop copy", sh.panel.board.list.selection().?.text);

    // Toggle pin on `menu_entry`: must pin `chosen entry` by id, not the new selection at index 0.
    const pin_out = sh.applyBoardMenu(menu_entry, .toggle_pin);
    try t.expect(pin_out.redraw);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    for (try f.store.list(arena.allocator(), "")) |row| {
        if (row.id == chosen.id) try t.expect(row.pinned_at != null);
        if (!std.mem.eql(u8, row.text, "chosen entry")) try t.expect(row.pinned_at == null);
    }

    // Lose focus before the menu closes, then pick Delete: deletes `chosen.id` and skips redraw.
    _ = sh.focusLost(false);
    try t.expect(sh.isHidden());
    const del_out = sh.applyBoardMenu(menu_entry, .delete);
    try t.expect(!del_out.redraw);
    try t.expectEqual(shell_mod.PasteOp.none, del_out.paste);

    _ = arena.reset(.retain_capacity);
    const remaining = try f.store.list(arena.allocator(), "");
    try t.expectEqual(@as(usize, 1), remaining.len);
    try t.expectEqualStrings("nested run-loop copy", remaining[0].text);
}

test "a transient Clipboard Capture failure keeps change_count so the next tick retries" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;

    sh.syncPasteboardCount();
    try t.expectEqual(@as(isize, 1), sh.change_count);
    _ = sh.captureTick();
    try t.expectEqual(@as(usize, 0), f.spy.read_board_calls);
    try t.expectEqual(@as(usize, 0), f.spy.pasteboard_reads);

    f.spy.change_count = 2;
    f.spy.clip_text = "recovered after busy";
    f.spy.fail_next_read = true;
    _ = sh.captureTick();
    try t.expectEqual(@as(isize, 1), sh.change_count);

    // Next 500 ms tick retries the same change_count = 2 and stores the entry.
    _ = sh.captureTick();
    try t.expectEqual(@as(isize, 2), sh.change_count);
    try t.expectEqual(@as(usize, 1), f.spy.read_board_calls);
    try t.expect(f.spy.pasteboard_reads > 0);

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const rows = try f.store.list(arena.allocator(), "");
    try t.expectEqual(@as(usize, 1), rows.len);
    try t.expectEqualStrings("recovered after busy", rows[0].text);

    // Duplicate copy (`Store.capture` -> false) still advances `change_count`.
    f.spy.change_count = 3;
    _ = sh.captureTick();
    try t.expectEqual(@as(isize, 3), sh.change_count);
}

test "session expiry, self-frontmost summon, hidden suggest replies, and paste ordering hold their contracts" {
    var f: ShellFixture = undefined;
    try f.init(.{ .with_icon_worker = true, .with_tester = true });
    defer f.deinit();
    const sh = &f.sh;
    const tester = &f.tester;
    _ = try f.store.add(.{ .text = "paste me" }, "com.apple.Notes", "Notes", 900);
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Calendar.app"));

    // 1. Open search, type "cal" (caching an icon PNG + duped path key), then summon when ownPid is frontmost.
    _ = sh.hotKey(.search, false);
    tester.typeText("cal");
    tester.frame();
    f.wake.wait();
    _ = sh.pollIcons();
    try t.expectEqual(@as(usize, 1), sh.icons.count());
    const seq = sh.panel.pendingSuggestSeq();
    try t.expect(sh.shouldSendSuggest(seq));

    // Hide (arms retention timer); late web suggestion while hidden must NOT request a window redraw.
    const hide_out = sh.hotKey(.search, true);
    try t.expectEqual(shell_mod.WindowOp.hide, hide_out.window);
    try t.expect(hide_out.expiry_ms != null);
    const sug_out = sh.receiveSuggestions(seq, "cal", "[\"cal\",[\"calendar 2026\"]]");
    try t.expect(!sug_out.redraw);

    // Summon while frontmost pid == ownPid: keeps previous Safari paste_target without leaking.
    f.spy.front_pid = f.spy.own_pid_val;
    f.spy.front_bundle = "com.nanospot.app";
    f.spy.front_name = "Nanospot";
    _ = sh.hotKey(.clipboard, false);
    try t.expectEqual(@as(i32, 77), sh.paste_target.pid);
    try t.expectEqualStrings("Safari", sh.panel.board.paste_target);

    // 2. Return on board pastes: hides window and emits `.deliver = 77` in one Outcome.
    tester.frame();
    sh.panel.ask(.{ .clipboard = .{ .paste = sh.panel.board.list.selection().? } });
    const paste_out = sh.applyPending();
    try t.expectEqual(shell_mod.WindowOp.hide, paste_out.window);
    try t.expectEqual(shell_mod.PasteOp{ .deliver = 77 }, paste_out.paste);

    // 3. Expire retention after 6 minutes: evicts cached icons cleanly (verified by t.allocator).
    f.spy.clock.advance(6 * 60);
    const exp_out = sh.expireRetention();
    try t.expect(exp_out.release_idle);
    try t.expectEqual(@as(usize, 0), sh.icons.count());
}

test "keystroke pending stays open until a frame presents or the panel hides" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Calendar.app"));

    _ = sh.hotKey(.search, false);
    sh.panel.field.set("cal");
    sh.panel.refresh();
    try t.expect(sh.panel.keystrokePending());

    _ = sh.framePresented(false);
    try t.expect(sh.panel.keystrokePending());

    _ = sh.framePresented(true);
    try t.expect(!sh.panel.keystrokePending());

    sh.panel.field.set("ca");
    sh.panel.refresh();
    try t.expect(sh.panel.keystrokePending());
    _ = sh.hotKey(.search, true);
    try t.expect(!sh.panel.keystrokePending());
}

test "app icons pack from raw pixels with zero decodes and release on expiry" {
    var f: ShellFixture = undefined;
    try f.init(.{ .with_icon_worker = true, .with_tester = true, .scale = 2 });
    defer f.deinit();
    const sh = &f.sh;
    const tester = &f.tester;
    _ = try f.store.add(.{ .file = "/Applications/Notes.app" }, "com.apple.Finder", "Finder", 900);
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Calendar.app"));

    _ = sh.hotKey(.search, false);
    tester.typeText("cal");
    tester.frame();
    try t.expectEqual(@as(usize, 0), sh.icons.count());
    try t.expectEqual(@as(usize, 0), tester.ctx.text.images.entries.count());
    f.wake.wait();
    try t.expect(sh.pollIcons().redraw);
    tester.frame();

    try t.expectEqual(@as(usize, 1), sh.icons.count());
    try t.expectEqual(@as(usize, 0), tester.ctx.text.images.headers.count());
    try t.expectEqual(@as(u32, 8), tester.ctx.text.images.decodes_left);
    try t.expectEqual(@as(usize, 1), tester.ctx.text.images.entries.count());

    const atlas_side = std.math.sqrt(tester.ctx.text.images.pixels.len / 4);
    const atlas_side_f: f32 = @floatFromInt(atlas_side);
    var it = tester.ctx.text.images.entries.valueIterator();
    const e = it.next().?.entry.?;
    const ax: usize = @intFromFloat(@round(e.uv[0] * atlas_side_f));
    const ay: usize = @intFromFloat(@round(e.uv[1] * atlas_side_f));
    try t.expectEqualSlices(u8, HostSpy.sample_icon_bgra[0..8], tester.ctx.text.images.pixels[((ay + 0) * atlas_side + ax) * 4 ..][0..8]);
    try t.expectEqualSlices(u8, HostSpy.sample_icon_bgra[8..16], tester.ctx.text.images.pixels[((ay + 1) * atlas_side + ax) * 4 ..][0..8]);

    _ = sh.hotKey(.clipboard, false);
    tester.frame();
    f.wake.wait();
    try t.expect(sh.pollIcons().redraw);
    tester.frame();
    try t.expectEqual(@as(usize, 2), sh.icons.count());
    try t.expectEqual(@as(usize, 0), tester.ctx.text.images.headers.count());
    try t.expectEqual(@as(u32, 8), tester.ctx.text.images.decodes_left);
    try t.expectEqual(@as(usize, 2), tester.ctx.text.images.entries.count());

    _ = sh.hotKey(.clipboard, true);
    f.spy.clock.advance(6 * 60);
    _ = sh.expireRetention();
    try t.expectEqual(@as(usize, 0), sh.icons.count());
}

test "open and reveal request hide before handing the target to the host" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;
    _ = try f.store.add(.{ .text = "https://example.com" }, "com.apple.Safari", "Safari", 900);
    _ = try f.store.add(.{ .file = "/tmp/sample.txt" }, "com.apple.Finder", "Finder", 901);

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const entries = try f.store.list(arena.allocator(), "");
    const file_entry = entries[0];
    const url_entry = entries[1];

    _ = sh.hotKey(.search, false);
    sh.panel.ask(.{ .open = "/Applications/Calendar.app" });
    const search_open = sh.applyPending();
    try t.expectEqual(shell_mod.WindowOp.hide, search_open.window);
    try t.expectEqualStrings("/Applications/Calendar.app", search_open.action.open);
    try t.expectEqual(@as(usize, 0), f.spy.opened.items.len);

    _ = sh.hotKey(.search, false);
    sh.panel.ask(.{ .reveal = "/tmp/sample.txt" });
    const search_reveal = sh.applyPending();
    try t.expectEqual(shell_mod.WindowOp.hide, search_reveal.window);
    try t.expectEqualStrings("/tmp/sample.txt", search_reveal.action.reveal);
    try t.expectEqual(@as(usize, 0), f.spy.revealed.items.len);

    _ = sh.hotKey(.clipboard, false);
    sh.panel.ask(.{ .clipboard = .{ .open = url_entry.text } });
    const board_open = sh.applyPending();
    try t.expectEqual(shell_mod.WindowOp.hide, board_open.window);
    try t.expectEqualStrings(url_entry.text, board_open.action.open);
    try t.expectEqual(@as(usize, 0), f.spy.opened.items.len);

    _ = sh.hotKey(.clipboard, false);
    sh.panel.ask(.{ .clipboard = .{ .reveal = file_entry.filePath().? } });
    const board_reveal = sh.applyPending();
    try t.expectEqual(shell_mod.WindowOp.hide, board_reveal.window);
    try t.expectEqualStrings(file_entry.filePath().?, board_reveal.action.reveal);
    try t.expectEqual(@as(usize, 0), f.spy.revealed.items.len);

    _ = sh.hotKey(.clipboard, false);
    sh.panel.ask(.{ .clipboard = .{ .actions = file_entry } });
    const menu_entry = sh.applyPending().actions_menu orelse return error.ExpectedActionsMenu;
    const menu_reveal = sh.applyBoardMenu(menu_entry, .reveal);
    try t.expectEqual(shell_mod.WindowOp.hide, menu_reveal.window);
    try t.expectEqualStrings(file_entry.filePath().?, menu_reveal.action.reveal);
    try t.expectEqual(@as(usize, 0), f.spy.revealed.items.len);
}

test "board paste writes the clipboard before hiding and delivering" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;
    _ = try f.store.add(.{ .text = "paste ordered" }, "com.apple.Notes", "Notes", 900);

    _ = sh.hotKey(.clipboard, false);
    const entry = sh.panel.board.list.selection().?;
    sh.panel.ask(.{ .clipboard = .{ .paste = entry } });
    const pending_paste = sh.applyPending();
    try t.expectEqual(@as(usize, 1), f.spy.clipboard_writes);
    try t.expectEqual(shell_mod.WindowOp.hide, pending_paste.window);
    try t.expectEqual(shell_mod.ActionOp.none, pending_paste.action);
    try t.expectEqual(shell_mod.PasteOp{ .deliver = 77 }, pending_paste.paste);

    _ = sh.hotKey(.clipboard, false);
    sh.panel.ask(.{ .clipboard = .{ .actions = entry } });
    const menu_entry = sh.applyPending().actions_menu orelse return error.ExpectedActionsMenu;
    const menu_paste = sh.applyBoardMenu(menu_entry, .paste);
    try t.expectEqual(@as(usize, 2), f.spy.clipboard_writes);
    try t.expectEqual(shell_mod.WindowOp.hide, menu_paste.window);
    try t.expectEqual(shell_mod.ActionOp.none, menu_paste.action);
    try t.expectEqual(shell_mod.PasteOp{ .deliver = 77 }, menu_paste.paste);
}

test "a summon while ⌘V waits for the target cancels the paste" {
    const Step = shell_mod.PasteDelivery.Step;
    var f: ShellFixture = undefined;
    try f.init(.{ .with_store = false });
    defer f.deinit();
    const sh = &f.sh;

    try t.expectEqual(Step.poll, sh.paste.begin(77, false));
    _ = sh.hotKey(.search, false);
    try t.expect(!sh.isHidden());
    try t.expectEqual(@as(?i32, null), sh.paste.pendingPid());
    try t.expectEqual(Step.none, sh.paste.step(true));
    try t.expectEqual(Step.none, sh.paste.step(true));

    _ = sh.hotKey(.search, true);
    try t.expect(sh.isHidden());
    try t.expectEqual(Step.settle, sh.paste.begin(77, true));
    _ = sh.hotKey(.clipboard, false);
    try t.expect(!sh.isHidden());
    try t.expectEqual(Step.none, sh.paste.step(true));
}

test "⌘V posts only when the target is still frontmost after settling" {
    const Step = shell_mod.PasteDelivery.Step;
    var paste: shell_mod.PasteDelivery = .{};

    try t.expectEqual(Step.poll, paste.begin(77, false));
    try t.expectEqual(Step.settle, paste.step(true));
    try t.expectEqual(Step.fail, paste.step(false));
    try t.expectEqual(@as(?i32, null), paste.pendingPid());

    try t.expectEqual(Step.settle, paste.begin(77, true));
    try t.expectEqual(Step.fail, paste.step(null));

    try t.expectEqual(Step.settle, paste.begin(77, true));
    try t.expectEqual(Step.post, paste.step(true));
    try t.expectEqual(Step.none, paste.step(true));

    try t.expectEqual(Step.poll, paste.begin(77, false));
    for (1..shell_mod.PasteDelivery.max_tries) |_| try t.expectEqual(Step.poll, paste.step(false));
    try t.expectEqual(Step.fail, paste.step(false));
}

test "layout never fetches icons on the main thread" {
    var f: ShellFixture = undefined;
    try f.init(.{
        .spy = .{ .main_thread_id = std.Thread.getCurrentId() },
        .with_icon_worker = true,
        .with_tester = true,
    });
    defer f.deinit();
    const sh = &f.sh;
    const tester = &f.tester;
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Calendar.app"));

    _ = sh.hotKey(.search, false);
    tester.typeText("cal");
    tester.frame();
    try t.expectEqual(@as(usize, 0), f.spy.main_thread_calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), tester.ctx.text.images.entries.count());

    f.wake.wait();
    try t.expect(sh.pollIcons().redraw);
    try t.expectEqual(@as(usize, 1), f.spy.icon_calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), f.spy.main_thread_calls.load(.seq_cst));

    tester.frame();
    try t.expectEqual(@as(usize, 1), tester.ctx.text.images.entries.count());
}

const WakeCounter = struct {
    sem: std.Io.Semaphore = .{ .permits = 0 },
    count: std.atomic.Value(usize) = .init(0),

    fn wake(ctx: ?*anyopaque) void {
        const w: *@This() = @ptrCast(@alignCast(ctx));
        _ = w.count.fetchAdd(1, .seq_cst);
        w.sem.post(t.io);
    }

    fn binding(w: *@This()) icons_mod.Wake {
        return .{ .ctx = w, .wake = wake };
    }
};

test "two files with one extension cause one fetch, folders share one key, and apps keep bundle keys" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "docs");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "docs/shared_first.pdf", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "docs/shared_SECOND.PDF", .data = "" });
    try tmp.dir.createDirPath(t.io, "shared_alpha");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "shared_alpha/one.pdf", .data = "" });
    try tmp.dir.createDirPath(t.io, "shared_beta.dir");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "shared_beta.dir/two.pdf", .data = "" });
    try tmp.dir.createDirPath(t.io, "Apps/SharedOne.app/Contents");
    try tmp.dir.createDirPath(t.io, "Apps/SharedTwo.app/Contents");
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];

    var f: ShellFixture = undefined;
    try f.init(.{
        .with_icon_worker = true,
        .with_tester = true,
        .width = chrome.metrics.width,
        .height = chrome.metrics.expanded_height,
    });
    defer f.deinit();
    const sh = &f.sh;
    const tester = &f.tester;

    const apps = try std.fs.path.join(t.allocator, &.{ root, "Apps" });
    defer t.allocator.free(apps);
    try search.scanApps(&f.cat, t.io, apps);
    const idx = try std.fs.path.join(t.allocator, &.{ root, "names.flix" });
    defer t.allocator.free(idx);
    try f.cat.buildIndex(idx, root);

    _ = sh.hotKey(.search, false);
    sh.panel.field.set("pdf");
    sh.panel.refresh();
    tester.frame();
    while (sh.icons.hasPending()) {
        f.wake.wait();
        _ = sh.pollIcons();
    }
    try t.expectEqual(@as(usize, 1), f.spy.icon_calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 1), sh.icons.count());

    sh.panel.field.set("shared");
    sh.panel.refresh();
    tester.frame();
    while (sh.icons.hasPending()) {
        f.wake.wait();
        _ = sh.pollIcons();
    }
    try t.expectEqual(@as(usize, 4), f.spy.icon_calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 4), sh.icons.count());

    tester.frame();
    try t.expectEqual(@as(usize, 4), tester.ctx.text.images.entries.count());
    try t.expectEqual(@as(usize, 4), f.spy.icon_calls.load(.seq_cst));
}

test "many icons arriving together cause one redraw and cache caps at max_icons" {
    var entered: std.Io.Semaphore = .{ .permits = 0 };
    var gate: std.Io.Semaphore = .{ .permits = 0 };
    var wake: WakeCounter = .{};
    var f: ShellFixture = undefined;
    try f.init(.{
        .spy = .{ .entered = &entered, .gate = &gate },
        .icon_wake = wake.binding(),
        .with_tester = true,
        .width = chrome.metrics.width,
        .height = chrome.metrics.expanded_height,
    });
    defer f.deinit();
    defer gate.post(t.io);
    const sh = &f.sh;
    const tester = &f.tester;
    try h.addNumberedApps(&f.cat, 70);

    _ = sh.hotKey(.search, false);
    tester.typeText("app");
    tester.frame();
    entered.waitUncancelable(t.io);
    gate.post(t.io);

    while (sh.icons.hasPending()) {
        wake.sem.waitUncancelable(t.io);
        const out = sh.pollIcons();
        try t.expect(out.redraw);
    }
    try t.expectEqual(@as(usize, 1), wake.count.load(.seq_cst));
    try t.expect(!sh.pollIcons().redraw);
    const first_batch = sh.icons.count();
    try t.expect(first_batch >= 4);

    f.spy.entered = null;
    f.spy.gate = null;
    for (0..69) |_| _ = tester.shortcut(.{ .key = ui.Shortcut.down });
    while (sh.icons.hasPending()) {
        wake.sem.waitUncancelable(t.io);
        _ = sh.pollIcons();
    }
    try t.expectEqual(shell_mod.max_icons, sh.icons.count());
    try t.expectEqual(shell_mod.max_icons, f.spy.icon_calls.load(.seq_cst));
}

test "frequent apps prefetch at launch and at hide without redrawing while hidden" {
    var f: ShellFixture = undefined;
    try f.init(.{
        .with_icon_worker = true,
        .with_tester = true,
        .width = chrome.metrics.width,
        .height = chrome.metrics.expanded_height,
    });
    defer f.deinit();
    const sh = &f.sh;
    const tester = &f.tester;
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Calendar.app"));
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Notes.app"));
    try f.store.recordAppOpen("/Applications/Calendar.app", 900);

    _ = sh.launched(true);
    try t.expect(sh.icons.hasPending());
    while (sh.icons.hasPending()) {
        f.wake.wait();
        const out = sh.pollIcons();
        try t.expect(!out.redraw);
    }
    try t.expectEqual(@as(usize, 1), sh.icons.count());
    try t.expectEqual(@as(usize, 1), f.spy.icon_calls.load(.seq_cst));

    _ = sh.hotKey(.search, false);
    tester.frame();
    try t.expectEqual(@as(usize, 1), tester.ctx.text.images.entries.count());
    try t.expectEqual(@as(usize, 1), f.spy.icon_calls.load(.seq_cst));

    _ = sh.framePresented(true);
    tester.typeText("cal");
    sh.panel.ask(.{ .open = "/Applications/Notes.app" });
    _ = sh.applyPending();
    try t.expect(sh.isHidden());
    try t.expect(sh.icons.hasPending());
    while (sh.icons.hasPending()) {
        f.wake.wait();
        const out = sh.pollIcons();
        try t.expect(!out.redraw);
    }
    try t.expectEqual(@as(usize, 2), sh.icons.count());
    try t.expectEqual(@as(usize, 2), f.spy.icon_calls.load(.seq_cst));

    _ = sh.hotKey(.search, false);
    sh.panel.clearField();
    tester.frame();
    try t.expectEqual(@as(usize, 2), tester.ctx.text.images.entries.count());
    try t.expectEqual(@as(usize, 2), f.spy.icon_calls.load(.seq_cst));

    _ = sh.hotKey(.search, true);
    try t.expect(sh.icons.hasPending());
    while (sh.icons.hasPending()) {
        f.wake.wait();
        try t.expect(!sh.pollIcons().redraw);
    }
    try t.expectEqual(@as(usize, 2), sh.icons.count());

    _ = sh.hotKey(.search, false);
    sh.panel.retention_seconds = 0;
    _ = sh.hotKey(.search, true);
    try t.expect(!sh.icons.hasPending());
    try t.expectEqual(@as(usize, 0), sh.icons.count());
}

test "icon worker drops results from a forgotten session and null fetches do not loop" {
    var entered: std.Io.Semaphore = .{ .permits = 0 };
    var gate: std.Io.Semaphore = .{ .permits = 0 };
    var finished: std.Io.Semaphore = .{ .permits = 0 };
    var f: ShellFixture = undefined;
    try f.init(.{
        .spy = .{ .entered = &entered, .gate = &gate, .finished = &finished },
        .with_icon_worker = true,
        .with_tester = true,
        .width = chrome.metrics.width,
        .height = chrome.metrics.expanded_height,
    });
    defer f.deinit();
    defer gate.post(t.io);
    const sh = &f.sh;
    const tester = &f.tester;
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Calendar.app"));
    try f.cat.addApp(try t.allocator.dupe(u8, "/Applications/Notes.app"));

    _ = sh.hotKey(.search, false);
    tester.typeText("cal");
    tester.frame();
    entered.waitUncancelable(t.io);

    _ = sh.hotKey(.search, true);
    f.spy.clock.advance(6 * 60);
    const exp = sh.expireRetention();
    try t.expect(exp.release_idle);
    try t.expectEqual(@as(usize, 0), sh.icons.count());
    try t.expect(!sh.icons.hasPending());

    gate.post(t.io);
    finished.waitUncancelable(t.io);
    f.spy.entered = null;
    f.spy.gate = null;
    f.spy.finished = null;

    _ = sh.hotKey(.search, false);
    tester.typeText("not");
    tester.frame();
    while (sh.icons.hasPending()) {
        f.wake.wait();
        _ = sh.pollIcons();
    }
    try t.expectEqual(@as(usize, 1), sh.icons.count());
    try t.expect(sh.icons.entries.contains("app:/Applications/Notes.app"));
    try t.expect(!sh.icons.entries.contains("app:/Applications/Calendar.app"));

    sh.icons.clear();
    f.spy.null_icons = true;
    const before_null = f.spy.icon_calls.load(.seq_cst);
    sh.panel.field.set("cal");
    sh.panel.refresh();
    tester.frame();
    while (sh.icons.hasPending()) {
        f.wake.wait();
        try t.expect(!sh.pollIcons().redraw);
    }
    tester.frame();
    try t.expectEqual(@as(usize, 0), sh.icons.count());
    try t.expect(!sh.icons.hasPending());
    try t.expectEqual(before_null + 1, f.spy.icon_calls.load(.seq_cst));
}

test "board thumbnails decode on the worker in one batch and only the first page survives hide and expiry" {
    var entered: std.Io.Semaphore = .{ .permits = 0 };
    var gate: std.Io.Semaphore = .{ .permits = 0 };
    var wake: WakeCounter = .{};
    var f: ShellFixture = undefined;
    try f.init(.{
        .spy = .{ .main_thread_id = std.Thread.getCurrentId(), .entered = &entered, .gate = &gate },
        .icon_wake = wake.binding(),
        .with_tester = true,
        .scale = 2,
    });
    defer f.deinit();
    defer gate.post(t.io);
    const sh = &f.sh;
    const tester = &f.tester;
    var png_buf: [16]u8 = undefined;
    for (0..12) |i| {
        const png = try std.fmt.bufPrint(&png_buf, "img-{d}", .{i});
        _ = try f.store.add(.{ .image = .{ .name = "Shot", .png = png, .thumbnail = &h.valid_png, .width = 100, .height = 100 } }, "com.apple.screencaptureui", "Screenshot", @floatFromInt(100 + i));
    }

    _ = sh.hotKey(.clipboard, false);
    tester.frame();
    try t.expectEqual(@as(usize, 0), f.spy.main_thread_calls.load(.seq_cst));
    try t.expectEqual(@as(u32, 8), tester.ctx.text.images.decodes_left);
    try t.expectEqual(@as(usize, 0), tester.ctx.text.images.entries.count());
    try t.expect(sh.icons.hasPending());

    entered.waitUncancelable(t.io);
    gate.post(t.io);
    while (sh.icons.hasPending()) {
        wake.sem.waitUncancelable(t.io);
        try t.expect(sh.pollIcons().redraw);
    }
    try t.expectEqual(@as(usize, 1), wake.count.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), f.spy.main_thread_calls.load(.seq_cst));

    tester.frame();
    try t.expectEqual(@as(u32, 8), tester.ctx.text.images.decodes_left);
    try t.expect(tester.ctx.text.images.entries.count() >= 8);

    f.spy.entered = null;
    f.spy.gate = null;
    tester.scroll(150, 300, -1e6);
    tester.settle(1);
    while (sh.icons.hasPending()) {
        wake.sem.waitUncancelable(t.io);
        _ = sh.pollIcons();
    }
    const before_hide = f.spy.decode_calls.load(.seq_cst);
    try t.expectEqual(@as(usize, 13), before_hide);

    _ = sh.hotKey(.clipboard, true);
    f.spy.clock.advance(6 * 60);
    const exp = sh.expireRetention();
    try t.expect(exp.release_idle);

    var fresh: ui.Tester = undefined;
    try fresh.init(t.allocator, sh.view(), .{ .width = board_mod.board_metrics.width, .height = board_mod.board_metrics.height, .scale = 2 });
    defer fresh.deinit();

    _ = sh.hotKey(.clipboard, false);
    fresh.frame();
    try t.expectEqual(@as(u32, 8), fresh.ctx.text.images.decodes_left);
    try t.expectEqual(@as(usize, chrome.metrics.max_visible_rows), fresh.ctx.text.images.entries.count());
    while (sh.icons.hasPending()) {
        wake.sem.waitUncancelable(t.io);
        _ = sh.pollIcons();
    }
    try t.expectEqual(before_hide + 1, f.spy.decode_calls.load(.seq_cst));

    fresh.scroll(150, 300, -1e6);
    fresh.settle(1);
    while (sh.icons.hasPending()) {
        wake.sem.waitUncancelable(t.io);
        _ = sh.pollIcons();
    }
    try t.expectEqual(before_hide + 3, f.spy.decode_calls.load(.seq_cst));
}

test "warming the board while hidden prepares first-page rows and thumbnails, refreshes on capture, and loads older rows on scroll" {
    var f: ShellFixture = undefined;
    try f.init(.{ .with_icon_worker = true });
    defer f.deinit();
    const sh = &f.sh;
    var text_buf: [32]u8 = undefined;
    for (0..25) |i| {
        const line = try std.fmt.bufPrint(&text_buf, "entry {d}", .{i});
        _ = try f.store.add(.{ .text = line }, "com.apple.Notes", "Notes", @floatFromInt(100 + i));
    }
    _ = try f.store.add(.{ .image = .{ .name = "Warm One", .png = "w1", .thumbnail = &h.valid_png, .width = 80, .height = 80 } }, "com.apple.Preview", "Preview", 500);
    _ = try f.store.add(.{ .image = .{ .name = "Warm Two", .png = "w2", .thumbnail = &h.valid_png, .width = 80, .height = 80 } }, "com.apple.Preview", "Preview", 501);
    sh.syncPasteboardCount();

    sh.warmBoard();
    try t.expect(sh.icons.hasPending());
    while (sh.icons.hasPending()) {
        f.wake.wait();
        try t.expect(!sh.pollIcons().redraw);
    }

    try f.startTester(board_mod.board_metrics.width, board_mod.board_metrics.height, 2);
    const tester = &f.tester;

    _ = sh.hotKey(.clipboard, false);
    tester.frame();
    try t.expect(tester.hasText("27 entries"));
    try t.expect(tester.hasText("Warm Two"));
    try t.expect(tester.hasText("entry 24"));
    try t.expectEqual(@as(u32, 8), tester.ctx.text.images.decodes_left);
    try t.expect(tester.ctx.text.images.entries.count() >= 2);

    tester.scroll(150, 300, -1e6);
    tester.settle(1);
    try t.expect(tester.hasText("entry 0"));

    _ = sh.hotKey(.clipboard, true);
    f.spy.clock.advance(5);
    f.spy.change_count = 2;
    f.spy.clip_text = "copied while hidden";
    const cap = sh.captureTick();
    try t.expect(!cap.redraw);

    _ = sh.hotKey(.clipboard, false);
    tester.scroll(150, 300, 1e6);
    tester.settle(1);
    try t.expect(tester.hasText("28 entries"));
    try t.expect(tester.hasText("copied while hidden"));
}

test "warmHost at launch leaves the first hide no cold host calls" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;

    sh.warmHost();
    try t.expectEqual(@as(usize, 1), f.spy.deliver_checks);
    _ = sh.hotKey(.search, false);
    const hide_out = sh.hotKey(.search, true);
    try t.expectEqual(shell_mod.WindowOp.hide, hide_out.window);
    try t.expectEqual(@as(usize, 1), f.spy.deliver_checks);
}

test "search writes leave warm rows valid, pinned overflow still selects a hidden capture, and clear wakes ready kept images" {
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;
    var text_buf: [32]u8 = undefined;
    for (0..board_mod.board_metrics.first_page_rows) |i| {
        const line = try std.fmt.bufPrint(&text_buf, "pinned {d}", .{i});
        _ = try f.store.add(.{ .text = line }, "com.apple.Notes", "Notes", @floatFromInt(100 + i));
    }
    var list_arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer list_arena.deinit();
    for (try f.store.list(list_arena.allocator(), ""), 0..) |e, i| {
        try f.store.togglePin(e.id, @floatFromInt(200 + i));
    }

    sh.syncPasteboardCount();
    sh.warmBoard();

    const tok_before = f.store.changeToken();
    try f.store.recordQuery(.search, "cal", 300);
    try f.store.recordAppOpen("/Applications/Safari.app", 300);
    try t.expectEqual(tok_before, f.store.changeToken());
    try t.expectEqual(tok_before, sh.panel.board.warm_changes.?);

    _ = sh.hotKey(.clipboard, false);
    sh.panel.field.set("pinned");
    sh.panel.refresh();
    _ = sh.hotKey(.clipboard, true);
    sh.panel.field.clear();
    sh.panel.retained_board.query.clearRetainingCapacity();

    f.spy.clock.advance(5);
    f.spy.change_count = 2;
    f.spy.clip_text = "unpinned fresh copy";
    _ = sh.captureTick();

    _ = sh.hotKey(.clipboard, false);
    try t.expectEqualStrings("unpinned fresh copy", sh.panel.board.list.selection().?.text);

    var entered: std.Io.Semaphore = .{ .permits = 0 };
    var gate: std.Io.Semaphore = .{ .permits = 0 };
    var icon_spy: HostSpy = .{ .entered = &entered, .gate = &gate };
    defer icon_spy.deinit();
    var wake: WakeCounter = .{};
    var cache: icons_mod.Cache = .init(t.allocator, 64);
    defer cache.deinit();
    defer gate.post(t.io);
    cache.setDecoder(&icon_spy, HostSpy.decodePixels);
    cache.startWorker(t.io, &icon_spy, HostSpy.iconPixels, wake.binding());

    _ = cache.decodeOrEnqueue("entry.1", &h.valid_png, 32, 32, true);
    cache.prefetch("/Applications/Slow.app", .app);
    entered.waitUncancelable(t.io);
    gate.post(t.io);
    entered.waitUncancelable(t.io);
    cache.clear();
    gate.post(t.io);
    wake.sem.waitUncancelable(t.io);
    try t.expect(cache.poll());
    try t.expect(cache.lookupImage("entry.1") != null);
    try t.expectEqual(@as(usize, 1), cache.keptCount());
    try t.expectEqual(cache.lookupImage("entry.1").?.pixels.bgra.len, cache.keptBytes());
}

test "decodeOrEnqueue skips a key already queued in the other bucket and retainFirstPage promotes it" {
    var entered: std.Io.Semaphore = .{ .permits = 0 };
    var gate: std.Io.Semaphore = .{ .permits = 0 };
    var spy: HostSpy = .{ .entered = &entered, .gate = &gate };
    defer spy.deinit();
    var wake: WakeCounter = .{};
    var cache: icons_mod.Cache = .init(t.allocator, 64);
    defer cache.deinit();
    defer gate.post(t.io);
    cache.setDecoder(&spy, HostSpy.decodePixels);
    cache.startWorker(t.io, &spy, HostSpy.iconPixels, wake.binding());

    try t.expect(cache.decodeOrEnqueue("entry.1", &h.valid_png, 32, 32, false) == null);
    entered.waitUncancelable(t.io);
    try t.expect(cache.decodeOrEnqueue("entry.1", &h.valid_png, 32, 32, true) == null);
    gate.post(t.io);
    wake.sem.waitUncancelable(t.io);

    try t.expect(cache.poll());
    try t.expectEqual(@as(usize, 1), spy.decode_calls.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), cache.keptCount());
    try t.expectEqual(@as(usize, 0), cache.keptBytes());

    cache.retainFirstPage(&.{"entry.1"});
    try t.expectEqual(@as(usize, 1), cache.keptCount());
    try t.expectEqual(cache.lookupImage("entry.1").?.pixels.bgra.len, cache.keptBytes());
}

test "summoning search pages the File Index in on the search worker and a query sends no hint" {
    const core = @import("nanospot_core");
    const AdviseSpy = struct {
        main_thread: std.Thread.Id,
        calls: std.atomic.Value(usize) = .init(0),
        bytes: std.atomic.Value(usize) = .init(0),
        main_thread_calls: std.atomic.Value(usize) = .init(0),

        fn advise(ctx: ?*anyopaque, _: core.index.Mapped, _: usize, len: usize) void {
            const spy: *@This() = @ptrCast(@alignCast(ctx));
            _ = spy.calls.fetchAdd(1, .seq_cst);
            _ = spy.bytes.fetchAdd(len, .seq_cst);
            if (std.Thread.getCurrentId() == spy.main_thread) _ = spy.main_thread_calls.fetchAdd(1, .seq_cst);
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "alpha.txt", .data = "" });
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const idx = try std.fs.path.join(t.allocator, &.{ root, "names.flix" });
    defer t.allocator.free(idx);

    var advise_spy: AdviseSpy = .{ .main_thread = std.Thread.getCurrentId() };
    var wake: h.WakeSignal = .{};
    var f: ShellFixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const sh = &f.sh;
    try f.cat.buildIndex(idx, root);
    f.cat.searcher.advise_ctx = &advise_spy;
    f.cat.searcher.advise_fn = AdviseSpy.advise;
    f.cat.startWorker(t.io, wake.binding());

    _ = sh.hotKey(.search, false);
    try t.expect(f.cat.searcher.hint != null or advise_spy.calls.load(.seq_cst) > 0);
    wake.wait();
    try t.expectEqual(f.cat.files.?.current.?.bytes.len, advise_spy.bytes.load(.seq_cst));
    try t.expectEqual(@as(usize, 0), advise_spy.main_thread_calls.load(.seq_cst));
    const calls_after_summon = advise_spy.calls.load(.seq_cst);
    try t.expect(calls_after_summon > 0);

    sh.panel.field.set("alpha");
    sh.panel.refresh();
    wake.wait();
    _ = sh.pollSearch();
    try t.expectEqual(calls_after_summon, advise_spy.calls.load(.seq_cst));
}

test "⌘, in the panel hides it and asks the host to open Settings" {
    var f: ShellFixture = undefined;
    try f.init(.{
        .with_store = false,
        .with_tester = true,
        .width = chrome.metrics.width,
        .height = chrome.metrics.expanded_height,
    });
    defer f.deinit();
    const sh = &f.sh;
    const tester = &f.tester;

    _ = sh.hotKey(.search, false);
    tester.settle(0.1);
    try t.expect(tester.shortcut(.{ .key = ',', .cmd = true }));
    const out = sh.applyPending();
    try t.expect(out.open_settings);
    try t.expectEqual(shell_mod.WindowOp.hide, out.window);
    try t.expect(out.action == .none);
    try t.expect(!sh.submitting);
}
