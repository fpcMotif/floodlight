const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const settings = @import("../settings.zig");
const chrome = @import("../chrome.zig");
const t = std.testing;

test "SMAppService statuses map to login item states" {
    try t.expectEqual(settings.LoginItem.off, settings.LoginItem.fromServiceStatus(0));
    try t.expectEqual(settings.LoginItem.on, settings.LoginItem.fromServiceStatus(1));
    try t.expectEqual(settings.LoginItem.needs_approval, settings.LoginItem.fromServiceStatus(2));
    try t.expectEqual(settings.LoginItem.not_found, settings.LoginItem.fromServiceStatus(3));
    try t.expectEqual(settings.LoginItem.unavailable, settings.LoginItem.fromServiceStatus(9));
}

test "the first launch from the installed bundle turns open at login on, and a stored choice wins after" {
    try t.expect(settings.registersAtLaunch(null, .off, true));
    try t.expect(!settings.registersAtLaunch(null, .off, false));
    try t.expect(!settings.registersAtLaunch(false, .off, true));
    try t.expect(!settings.registersAtLaunch(true, .off, true));
    try t.expect(!settings.registersAtLaunch(null, .unavailable, true));
    try t.expect(!settings.registersAtLaunch(null, .on, true));
    try t.expect(!settings.registersAtLaunch(null, .needs_approval, true));
}

test "only a bundle in /Applications counts as installed" {
    try t.expect(settings.isInstalledBundle("/Applications/Nanospot.app"));
    try t.expect(!settings.isInstalledBundle("/Users/me/devv/floodlight/app/zig-out/Nanospot.app"));
    try t.expect(!settings.isInstalledBundle("/Applications/Nanospot.app/Contents/MacOS/nanospot"));
    try t.expect(!settings.isInstalledBundle("/private/var/folders/x/AppTranslocation/y/d/Nanospot.app"));
}

test "Settings stays on a screen narrower than the window" {
    const narrow: @import("../permission.zig").Rect = .{ .x = -400, .y = 0, .w = 400, .h = 900 };
    const f = settings.centredFrame(narrow, 460, 330);
    try t.expectEqual(narrow.x, f.x);
}

test "stored flags read back what was written and ignore anything else" {
    try t.expectEqual(@as(?bool, true), settings.storedFlag(settings.flagValue(true)));
    try t.expectEqual(@as(?bool, false), settings.storedFlag(settings.flagValue(false)));
    try t.expectEqual(@as(?bool, false), settings.storedFlag("false"));
    try t.expectEqual(@as(?bool, null), settings.storedFlag(null));
    try t.expectEqual(@as(?bool, null), settings.storedFlag("maybe"));
}

test "Settings opens centred on the cursor's screen, a display left of the main one included" {
    const ipad: @import("../permission.zig").Rect = .{ .x = -1314, .y = 95, .w = 1314, .h = 985 };
    const f = settings.centredFrame(ipad, 460, 330);
    try t.expectEqual(@as(f64, -887), f.x);
    try t.expectEqual(@as(f64, 422.5), f.y);
    try t.expect(f.x >= ipad.x and f.x + f.w <= ipad.x + ipad.w);
}

const Fixture = struct {
    s: settings.Settings = .{},
    requests: u32 = 0,
    tester: ui.Tester = undefined,

    fn init(f: *Fixture, login: settings.LoginItem) !void {
        f.* = .{ .s = .{ .login = login } };
        f.s.ctx = f;
        f.s.on_request = count;
        try f.tester.init(t.allocator, f.s.view(), .{ .width = settings.metrics.window_w, .height = settings.metrics.window_h });
        f.tester.settle(0.1);
    }

    fn deinit(f: *Fixture) void {
        f.tester.deinit();
    }

    fn count(ctx: ?*anyopaque) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.requests += 1;
    }

    fn clickSwitch(f: *Fixture, title: []const u8) !void {
        const r = f.tester.findText(title) orelse return error.NoRow;
        const right: f32 = @floatCast(settings.metrics.window_w);
        f.tester.click(right - chrome.space.bar - chrome.space.edge - 30, r.y + settings.metrics.row_height / 4);
    }
};

test "the open at login switch asks to toggle it" {
    var f: Fixture = undefined;
    try f.init(.off);
    defer f.deinit();
    try f.clickSwitch("Open at login");
    try t.expectEqual(@as(u32, 1), f.requests);
    try t.expectEqual(@as(?settings.Request, .toggle_open_at_login), f.s.takePending());
    try t.expectEqual(@as(?settings.Request, null), f.s.takePending());
}

test "the web suggestions switch asks to toggle them" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();
    try f.clickSwitch("Web suggestions");
    try t.expectEqual(@as(?settings.Request, .toggle_web_suggestions), f.s.takePending());
}

test "a pending approval offers Login Items" {
    var f: Fixture = undefined;
    try f.init(.needs_approval);
    defer f.deinit();
    try f.tester.clickText("Open Login Items");
    try t.expectEqual(@as(?settings.Request, .open_login_items), f.s.takePending());
}

test "outside the app bundle open at login has no switch" {
    var f: Fixture = undefined;
    try f.init(.unavailable);
    defer f.deinit();
    try f.clickSwitch("Open at login");
    try t.expectEqual(@as(?settings.Request, null), f.s.takePending());
}

test "Escape and Command-W ask to close" {
    var f: Fixture = undefined;
    try f.init(.off);
    defer f.deinit();
    try t.expect(f.tester.shortcut(.{ .key = ui.Shortcut.escape }));
    try t.expectEqual(@as(?settings.Request, .close), f.s.takePending());
    try t.expect(f.tester.shortcut(.{ .key = 'w', .cmd = true }));
    try t.expectEqual(@as(?settings.Request, .close), f.s.takePending());
}

test "all three tabs are reachable by pointer, Cmd+1..3, and Left/Right arrow keys" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();

    try t.expectEqual(settings.Tab.general, f.s.tab);
    try t.expect(f.tester.hasText("General"));
    try t.expect(f.tester.hasText("Shortcuts"));
    try t.expect(f.tester.hasText("Permissions"));

    // Pointer click switches tabs
    try f.tester.clickText("Shortcuts");
    try t.expectEqual(settings.Tab.shortcuts, f.s.tab);
    try t.expect(f.tester.hasText("Clipboard History"));

    try f.tester.clickText("Permissions");
    try t.expectEqual(settings.Tab.permissions, f.s.tab);
    try t.expect(f.tester.hasText("Full Disk Access"));

    // Cmd+1..3 switches tabs
    try t.expect(f.tester.shortcut(.{ .key = '1', .cmd = true }));
    try t.expectEqual(settings.Tab.general, f.s.tab);
    try t.expect(f.tester.shortcut(.{ .key = '2', .cmd = true }));
    try t.expectEqual(settings.Tab.shortcuts, f.s.tab);
    try t.expect(f.tester.shortcut(.{ .key = '3', .cmd = true }));
    try t.expectEqual(settings.Tab.permissions, f.s.tab);

    // Left/Right arrow keys switch tabs when tab bar has focus
    try t.expectEqual(settings.FocusTarget.tab_bar, f.s.focus);
    f.tester.key(.right);
    try t.expectEqual(settings.Tab.general, f.s.tab);
    f.tester.key(.left);
    try t.expectEqual(settings.Tab.permissions, f.s.tab);
    f.tester.key(.left);
    try t.expectEqual(settings.Tab.shortcuts, f.s.tab);
}

test "General tab renders all LoginItem states, inline error banner, and Web suggestions helper copy" {
    var f: Fixture = undefined;
    try f.init(.off);
    defer f.deinit();
    try t.expect(f.tester.containsText("Start Nanospot automatically"));
    try t.expect(f.tester.containsText("over the network"));

    f.s.login = .on;
    f.tester.frame();
    try t.expect(f.tester.containsText("starts automatically"));

    f.s.login = .needs_approval;
    f.tester.frame();
    try t.expect(f.tester.hasText("Approval required"));
    try t.expect(f.tester.hasText("Open Login Items"));

    f.s.login = .not_found;
    f.tester.frame();
    try t.expect(f.tester.containsText("not found by Login Items"));

    f.s.login = .unavailable;
    f.tester.frame();
    try t.expect(f.tester.hasText("Unavailable"));
    try t.expect(f.tester.containsText("outside the installed app bundle"));

    f.s.login = .off;
    f.s.setLoginError("Operation not permitted by system policy.");
    f.tester.frame();
    try t.expect(f.tester.hasText("Could not update Open at login"));
    try t.expect(f.tester.hasText("Operation not permitted by system policy."));

    f.s.setLoginError(null);
    f.tester.frame();
    try t.expect(!f.tester.hasText("Could not update Open at login"));
}

test "every switch passes a non-empty descriptive accessible label to ui.toggle" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();

    var switch_count: usize = 0;
    var saw_login = false;
    var saw_suggestions = false;
    for (f.tester.ctx.a11y_items.items) |item| {
        if (item.role == .switch_toggle) {
            switch_count += 1;
            try t.expect(item.label.len > 0);
            if (std.mem.eql(u8, item.label, "Open at login")) saw_login = true;
            if (std.mem.eql(u8, item.label, "Web suggestions")) saw_suggestions = true;
        }
    }
    try t.expectEqual(@as(usize, 2), switch_count);
    try t.expect(saw_login);
    try t.expect(saw_suggestions);
}

test "keyboard-only navigation traverses and activates controls on every tab" {
    var f: Fixture = undefined;
    try f.init(.needs_approval);
    defer f.deinit();

    // General tab: tab_bar -> open_at_login -> open_login_items -> web_suggestions
    try t.expectEqual(settings.FocusTarget.tab_bar, f.s.focus);
    try t.expect(f.tester.shortcut(.{ .key = ui.Shortcut.tab }));
    try t.expectEqual(settings.FocusTarget.open_at_login, f.s.focus);
    f.tester.typeText(" ");
    try t.expectEqual(@as(?settings.Request, .toggle_open_at_login), f.s.takePending());

    f.tester.key(.down);
    try t.expectEqual(settings.FocusTarget.open_login_items, f.s.focus);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.Request, .open_login_items), f.s.takePending());

    f.tester.key(.down);
    try t.expectEqual(settings.FocusTarget.web_suggestions, f.s.focus);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.Request, .toggle_web_suggestions), f.s.takePending());

    // Shift+Tab moves backward
    try t.expect(f.tester.shortcut(.{ .key = ui.Shortcut.tab, .shift = true }));
    try t.expectEqual(settings.FocusTarget.open_login_items, f.s.focus);

    // Permissions tab keyboard traversal
    try t.expect(f.tester.shortcut(.{ .key = '3', .cmd = true }));
    try t.expectEqual(settings.FocusTarget.tab_bar, f.s.focus);
    f.tester.key(.down);
    try t.expectEqual(settings.FocusTarget.grant_full_disk_access, f.s.focus);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.Request, .grant_full_disk_access), f.s.takePending());

    f.tester.key(.down);
    try t.expectEqual(settings.FocusTarget.open_full_disk_access, f.s.focus);
    f.tester.typeText(" ");
    try t.expectEqual(@as(?settings.Request, .open_full_disk_access_settings), f.s.takePending());

    f.tester.key(.down);
    try t.expectEqual(settings.FocusTarget.prompt_accessibility, f.s.focus);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.Request, .prompt_accessibility), f.s.takePending());
}

test "Shortcuts tab records valid bindings, rejects invalid ones, cancels cleanly with Escape, and resets to defaults" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();

    try t.expect(f.tester.shortcut(.{ .key = '2', .cmd = true }));
    try t.expect(f.tester.hasText("⌥ Space"));
    try t.expect(f.tester.hasText("⌥ ⇧ C"));

    // Move to Search shortcut and start recording via Return
    f.tester.key(.down);
    try t.expectEqual(settings.FocusTarget.search_shortcut, f.s.focus);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.HotKeySlot, .search), f.s.recording);
    try t.expect(f.tester.hasText("Press shortcut\u{2026}"));

    // Bare letter is rejected and keeps recording active
    f.tester.typeText("a");
    try t.expectEqual(@as(?settings.HotKeySlot, .search), f.s.recording);
    try t.expect(f.tester.hasText("Invalid shortcut"));
    try t.expectEqual(@as(?settings.Request, null), f.s.takePending());

    // Shift-only shortcut is rejected
    _ = f.tester.shortcut(.{ .key = 'a', .shift = true });
    try t.expectEqual(@as(?settings.HotKeySlot, .search), f.s.recording);
    try t.expectEqual(@as(?settings.Request, null), f.s.takePending());

    // Duplicate of Clipboard History shortcut is rejected
    _ = f.tester.shortcut(.{ .key = 'c', .alt = true, .shift = true });
    try t.expectEqual(@as(?settings.HotKeySlot, .search), f.s.recording);
    try t.expect(f.tester.containsText("Already assigned"));

    // Escape cancels recording WITHOUT closing Settings and restores focus to recorder
    _ = f.tester.shortcut(.{ .key = ui.Shortcut.escape });
    try t.expectEqual(@as(?settings.HotKeySlot, null), f.s.recording);
    try t.expectEqual(@as(?settings.Request, null), f.s.takePending());
    try t.expectEqual(settings.FocusTarget.search_shortcut, f.s.focus);

    // Record a valid custom shortcut (Cmd+Shift+K)
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.HotKeySlot, .search), f.s.recording);
    _ = f.tester.shortcut(.{ .key = 'k', .cmd = true, .shift = true });
    try t.expectEqual(@as(?settings.HotKeySlot, null), f.s.recording);
    try t.expectEqual(@as(?settings.Request, .update_search_hotkey), f.s.takePending());
    try t.expectEqual(@as(u21, 'k'), f.s.search_hotkey.key);
    try t.expect(f.s.search_hotkey.cmd and f.s.search_hotkey.shift);
    try t.expect(f.tester.hasText("⇧ ⌘ K"));

    // Conflict warning renders inline
    f.s.setHotkeyConflict(.search, "⇧ ⌘ K is already in use by another app.");
    f.tester.frame();
    try t.expect(f.tester.hasText("Search shortcut conflict"));
    try t.expect(f.tester.hasText("⇧ ⌘ K is already in use by another app."));

    // Reset to defaults restores both shortcuts and clears conflict
    try f.tester.clickText("Reset to Defaults");
    try t.expectEqual(@as(?settings.Request, .reset_hotkeys), f.s.takePending());
    try t.expect(f.s.search_hotkey.eql(settings.HotKeyBinding.default_search));
    try t.expect(f.s.clipboard_hotkey.eql(settings.HotKeyBinding.default_clipboard));
    try t.expectEqual(@as(?[]const u8, null), f.s.hotkeyConflict(.search));
}

test "HotKeyBinding serializes and parses cleanly for kv persistence" {
    var buf: [32]u8 = undefined;
    const s1 = settings.HotKeyBinding.default_search.formatStored(&buf);
    try t.expectEqualStrings("alt+space", s1);
    const p1 = settings.HotKeyBinding.parseStored(s1) orelse return error.ParseFailed;
    try t.expect(p1.eql(settings.HotKeyBinding.default_search));

    const s2 = settings.HotKeyBinding.default_clipboard.formatStored(&buf);
    try t.expectEqualStrings("alt+shift+c", s2);
    const p2 = settings.HotKeyBinding.parseStored(s2) orelse return error.ParseFailed;
    try t.expect(p2.eql(settings.HotKeyBinding.default_clipboard));

    try t.expectEqual(@as(?settings.HotKeyBinding, null), settings.HotKeyBinding.parseStored(null));
    try t.expectEqual(@as(?settings.HotKeyBinding, null), settings.HotKeyBinding.parseStored("a"));
    try t.expectEqual(@as(?settings.HotKeyBinding, null), settings.HotKeyBinding.parseStored("escape"));
}

test "Permissions tab reflects live Full Disk Access and Accessibility status" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();

    try t.expect(f.tester.shortcut(.{ .key = '3', .cmd = true }));
    try t.expect(f.tester.hasText("Not Granted"));
    try t.expect(f.tester.hasText("Grant Access"));
    try t.expect(f.tester.hasText("Request Accessibility"));

    f.s.full_disk_access = true;
    f.s.accessibility = true;
    f.tester.frame();
    try t.expect(f.tester.hasText("Granted"));
    try t.expect(!f.tester.hasText("Not Granted"));
    try t.expect(!f.tester.hasText("Grant Access"));
    try t.expect(f.tester.hasText("Open Accessibility"));
}
