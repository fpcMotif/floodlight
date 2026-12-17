const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const settings = @import("../settings.zig");
const chrome = @import("../chrome.zig");
const h = @import("helpers.zig");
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
        try f.initThemed(login, false);
    }

    fn initThemed(f: *Fixture, login: settings.LoginItem, dark: bool) !void {
        f.* = .{ .s = .{ .login = login } };
        f.s.ctx = f;
        f.s.on_request = count;
        try h.initThemed(&f.tester, f.s.view(), settings.metrics.window_w, settings.metrics.window_h, dark);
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

test "Settings renders rows and approval action in both light and dark appearances" {
    for (h.themes) |dark| {
        var on_fix: Fixture = undefined;
        try on_fix.initThemed(.on, dark);
        defer on_fix.deinit();
        try t.expectEqual(dark, on_fix.tester.ctx.theme.dark);
        try t.expect(on_fix.tester.hasText("Open at login"));
        try t.expect(on_fix.tester.hasText("Web suggestions"));

        var approval_fix: Fixture = undefined;
        try approval_fix.initThemed(.needs_approval, dark);
        defer approval_fix.deinit();
        try t.expectEqual(dark, approval_fix.tester.ctx.theme.dark);
        try t.expect(approval_fix.tester.hasText("Open Login Items"));
        try approval_fix.tester.clickText("Open Login Items");
        try t.expectEqual(@as(?settings.Request, .open_login_items), approval_fix.s.takePending());
    }
}
