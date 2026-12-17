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
        try f.initState(.{ .login = login });
    }

    fn initState(f: *Fixture, state: settings.Settings) !void {
        f.* = .{ .s = state };
        f.s.ctx = f;
        f.s.on_request = count;
        try f.tester.init(t.allocator, f.s.view(), .{ .width = settings.metrics.window_w, .height = f.s.windowHeight() });
        f.tester.settle(0.1);
    }

    fn expectNoClipping(f: *const Fixture) !void {
        const w: f32 = @floatCast(settings.metrics.window_w);
        const h: f32 = f.s.windowHeight();
        for (f.tester.ctx.nodes.items, 0..) |n, idx| {
            if (idx == 0) continue;
            try t.expect(n.rect.x >= -0.5);
            try t.expect(n.rect.y >= -0.5);
            try t.expect(n.rect.x + n.rect.w <= w + 0.5);
            try t.expect(n.rect.y + n.rect.h <= h + 0.5);
        }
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

test "all five LoginItem states render distinct UI with no clipping" {
    const states = [_]settings.LoginItem{ .off, .on, .needs_approval, .not_found, .unavailable };
    for (states) |state| {
        var f: Fixture = undefined;
        try f.init(state);
        defer f.deinit();
        try f.expectNoClipping();
        try t.expect(f.tester.hasText("General"));
        try t.expect(f.tester.hasText("Open at login"));
        switch (state) {
            .off => try t.expect(f.tester.hasText("Off")),
            .on => try t.expect(f.tester.hasText("On")),
            .needs_approval => {
                try t.expect(f.tester.hasText("Needs Approval"));
                try t.expect(f.tester.hasText("Open Login Items"));
                const title = f.tester.findText("Open at login").?;
                const action = f.tester.findText("Open Login Items").?;
                // Action button sits on its own dedicated sub-row below the main title.
                try t.expect(action.y > title.y + title.h);
            },
            .not_found => {
                try t.expect(f.tester.hasText("Not Registered"));
                try t.expect(f.tester.containsText("not registered yet"));
            },
            .unavailable => {
                try t.expect(f.tester.hasText("Unavailable"));
                try t.expect(f.tester.containsText("/Applications"));
            },
        }
    }
}

test "failed login registration displays an inline error banner until dismissed or cleared" {
    var f: Fixture = undefined;
    try f.init(.off);
    defer f.deinit();
    const base_h = f.s.windowHeight();

    f.s.applyLoginUpdate(.{
        .status = .off,
        .err = settings.LoginError.fromSlice("Operation not permitted by system policy."),
    });
    const err_h = f.s.windowHeight();
    try t.expect(err_h > base_h);
    f.tester.resize(@floatCast(settings.metrics.window_w), err_h);
    try f.expectNoClipping();
    try t.expect(f.tester.hasText("Could not update Open at login"));
    try t.expect(f.tester.containsText("Operation not permitted by system policy."));

    try f.tester.clickText("Dismiss");
    try t.expectEqual(@as(?settings.Request, .dismiss_login_error), f.s.takePending());

    f.s.clearLoginError();
    try t.expectEqual(base_h, f.s.windowHeight());
    f.tester.resize(@floatCast(settings.metrics.window_w), f.s.windowHeight());
    try t.expect(!f.tester.hasText("Could not update Open at login"));

    f.s.applyLoginUpdate(.{
        .status = .off,
        .err = settings.LoginError.fromSlice("Temporary registration error."),
    });
    try t.expect(f.s.login_error != null);
    f.s.applyLoginUpdate(.{ .status = .on, .err = null });
    try t.expect(f.s.login_error == null);
    try t.expectEqual(settings.LoginItem.on, f.s.login);
}

test "Web suggestions displays helper copy explaining network queries" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();
    try t.expect(f.tester.hasText("Web suggestions"));
    try t.expect(f.tester.containsText("over the network"));
}

test "Permissions section shows live status and emits system settings requests" {
    var f: Fixture = undefined;
    try f.initState(.{ .login = .on, .full_disk_access = false, .accessibility = false });
    defer f.deinit();
    try f.expectNoClipping();
    try t.expect(f.tester.hasText("Permissions"));
    try t.expect(f.tester.hasText("Full Disk Access"));
    try t.expect(f.tester.hasText("Accessibility"));
    try t.expect(f.tester.hasText("Not Granted"));
    try t.expect(!f.tester.hasText("Granted"));

    try f.tester.clickText("Open Full Disk Access");
    try t.expectEqual(@as(?settings.Request, .open_full_disk_access), f.s.takePending());
    try f.tester.clickText("Grant Accessibility");
    try t.expectEqual(@as(?settings.Request, .request_accessibility), f.s.takePending());

    f.s.full_disk_access = true;
    f.s.accessibility = true;
    f.tester.frame();
    try t.expect(f.tester.hasText("Granted"));
    try t.expect(!f.tester.hasText("Not Granted"));
}

test "Shortcuts section displays Search and Clipboard History hotkeys" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();
    try f.expectNoClipping();
    try t.expect(f.tester.hasText("Shortcuts"));
    try t.expect(f.tester.hasText("Search"));
    try t.expect(f.tester.hasText("Clipboard History"));
    try t.expect(f.tester.hasText("\u{2325}"));
    try t.expect(f.tester.hasText("Space"));
    try t.expect(f.tester.hasText("\u{21E7}"));
    try t.expect(f.tester.hasText("C"));
}

test "switchControl exposes non-empty accessible toggle labels" {
    var f: Fixture = undefined;
    try f.init(.on);
    defer f.deinit();
    var found_login = false;
    var found_web = false;
    for (f.tester.ctx.a11y_items.items) |item| {
        if (item.role != .switch_toggle) continue;
        try t.expect(item.label.len > 0);
        try t.expect(item.value.len > 0);
        if (std.mem.eql(u8, item.label, "Open at login")) found_login = true;
        if (std.mem.eql(u8, item.label, "Web suggestions")) found_web = true;
    }
    try t.expect(found_login);
    try t.expect(found_web);
}

test "keyboard navigation moves focus and activates every interactive control" {
    const S = ui.Shortcut;
    var f: Fixture = undefined;
    try f.initState(.{
        .login = .needs_approval,
        .login_error = settings.LoginError.fromSlice("Service registration denied."),
    });
    defer f.deinit();
    try f.expectNoClipping();

    try t.expectEqual(@as(?settings.FocusTarget, null), f.s.focused);

    // Tab moves to Open at login; Space activates it.
    try t.expect(f.tester.shortcut(.{ .key = S.tab }));
    try t.expectEqual(@as(?settings.FocusTarget, .open_at_login), f.s.focused);
    f.tester.typeText(" ");
    try t.expectEqual(@as(?settings.Request, .toggle_open_at_login), f.s.takePending());

    // Down moves to Open Login Items; Return activates it.
    try t.expect(f.tester.shortcut(.{ .key = S.down }));
    try t.expectEqual(@as(?settings.FocusTarget, .open_login_items), f.s.focused);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.Request, .open_login_items), f.s.takePending());

    // Tab moves to Dismiss error; Return activates it.
    try t.expect(f.tester.shortcut(.{ .key = S.tab }));
    try t.expectEqual(@as(?settings.FocusTarget, .dismiss_login_error), f.s.focused);
    try t.expect(f.tester.shortcut(.{ .key = S.enter }));
    try t.expectEqual(@as(?settings.Request, .dismiss_login_error), f.s.takePending());

    // Down moves to Web suggestions; Space shortcut activates it.
    try t.expect(f.tester.shortcut(.{ .key = S.down }));
    try t.expectEqual(@as(?settings.FocusTarget, .web_suggestions), f.s.focused);
    try t.expect(f.tester.shortcut(.{ .key = ' ' }));
    try t.expectEqual(@as(?settings.Request, .toggle_web_suggestions), f.s.takePending());

    // Tab moves to Full Disk Access; Return activates it.
    try t.expect(f.tester.shortcut(.{ .key = S.tab }));
    try t.expectEqual(@as(?settings.FocusTarget, .full_disk_access), f.s.focused);
    f.tester.key(.enter);
    try t.expectEqual(@as(?settings.Request, .open_full_disk_access), f.s.takePending());

    // Down moves to Accessibility; Space activates it.
    try t.expect(f.tester.shortcut(.{ .key = S.down }));
    try t.expectEqual(@as(?settings.FocusTarget, .accessibility), f.s.focused);
    f.tester.typeText(" ");
    try t.expectEqual(@as(?settings.Request, .request_accessibility), f.s.takePending());

    // Tab wraps back to Open at login; Shift+Tab and Up move backward.
    try t.expect(f.tester.shortcut(.{ .key = S.tab }));
    try t.expectEqual(@as(?settings.FocusTarget, .open_at_login), f.s.focused);
    try t.expect(f.tester.shortcut(.{ .key = S.tab, .shift = true }));
    try t.expectEqual(@as(?settings.FocusTarget, .accessibility), f.s.focused);
    try t.expect(f.tester.shortcut(.{ .key = S.up }));
    try t.expectEqual(@as(?settings.FocusTarget, .full_disk_access), f.s.focused);
}

test "keyboard navigation skips Open at login when unavailable" {
    const S = ui.Shortcut;
    var f: Fixture = undefined;
    try f.init(.unavailable);
    defer f.deinit();

    try t.expect(f.tester.shortcut(.{ .key = S.tab }));
    try t.expectEqual(@as(?settings.FocusTarget, .web_suggestions), f.s.focused);
    try t.expect(f.tester.shortcut(.{ .key = S.tab, .shift = true }));
    try t.expectEqual(@as(?settings.FocusTarget, .accessibility), f.s.focused);
}
