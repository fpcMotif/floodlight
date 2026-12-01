const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const chrome = @import("chrome.zig");
const space = chrome.space;
const type_size = chrome.type_size;
const Rect = @import("permission.zig").Rect;

pub const open_at_login_key = "open_at_login";
pub const web_suggestions_key = "web_suggestions";

pub const LoginItem = enum {
    off,
    on,
    needs_approval,
    not_found,
    unavailable,

    pub fn fromServiceStatus(status: isize) LoginItem {
        return switch (status) {
            0 => .off,
            1 => .on,
            2 => .needs_approval,
            3 => .not_found,
            else => .unavailable,
        };
    }

    pub fn isWanted(l: LoginItem) bool {
        return l == .on or l == .needs_approval;
    }
};

pub fn storedFlag(value: ?[]const u8) ?bool {
    const v = value orelse return null;
    if (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return false;
    return null;
}

pub fn flagValue(on: bool) []const u8 {
    return if (on) "1" else "0";
}

pub fn centredFrame(screen: Rect, w: f64, h: f64) Rect {
    return .{ .x = screen.x + @max(0, screen.w - w) / 2, .y = screen.y + @max(0, screen.h - h) / 2, .w = w, .h = h };
}

pub fn isInstalledBundle(bundle_path: []const u8) bool {
    return std.mem.startsWith(u8, bundle_path, "/Applications/") and std.mem.endsWith(u8, bundle_path, ".app");
}

pub fn registersAtLaunch(stored_choice: ?bool, login: LoginItem, installed: bool) bool {
    return installed and stored_choice == null and login == .off;
}

pub const Request = enum { toggle_open_at_login, toggle_web_suggestions, open_login_items, close };

pub const Settings = struct {
    login: LoginItem = .unavailable,
    web_suggestions: bool = true,
    pending: ?Request = null,
    ctx: ?*anyopaque = null,
    on_request: *const fn (ctx: ?*anyopaque) void = noRequest,

    fn noRequest(_: ?*anyopaque) void {}

    pub fn view(s: *Settings) ui.View {
        return .init(s, draw);
    }

    pub fn takePending(s: *Settings) ?Request {
        const r = s.pending orelse return null;
        s.pending = null;
        return r;
    }

    fn ask(s: *Settings, r: Request) void {
        s.pending = r;
        s.on_request(s.ctx);
    }

    fn draw(s: *Settings, c: *ui.Context) void {
        const S = ui.Shortcut;
        if (c.shortcut(.{ .key = S.escape }) or c.shortcut(.{ .key = 'w', .cmd = true })) s.ask(.close);
        const root = ui.div(c).column().sizeFull().px(space.bar).py(space.bar);
        defer root.end();
        const group = groupBox(c);
        defer group.end();
        s.loginRow(c);
        chrome.divider(c, .across);
        s.suggestionsRow(c);
    }

    fn loginRow(s: *Settings, c: *ui.Context) void {
        const row = settingRow(c, "Open at login");
        defer row.end();
        switch (s.login) {
            .unavailable => {},
            .needs_approval => {
                if (ui.button(c, "Open Login Items", .{ .size = type_size.chip }).clicked) s.ask(.open_login_items);
                if (switchControl(c, "Open at login", true)) s.ask(.toggle_open_at_login);
            },
            .off, .on, .not_found => if (switchControl(c, "Open at login", s.login == .on)) s.ask(.toggle_open_at_login),
        }
    }

    fn suggestionsRow(s: *Settings, c: *ui.Context) void {
        const row = settingRow(c, "Web suggestions");
        defer row.end();
        if (switchControl(c, "Web suggestions", s.web_suggestions)) s.ask(.toggle_web_suggestions);
    }
};

fn groupBox(c: *ui.Context) ui.Div {
    const th = c.theme;
    return ui.div(c).column().wFull().rounded(metrics.group_radius).bg(th.muted.alpha(chrome.fill.inspector))
        .border(chrome.outline(th)).borderW(chrome.metrics.hairline).clip();
}

fn settingRow(c: *ui.Context, title: []const u8) ui.Div {
    const row = ui.div(c).row().wFull().h(metrics.row_height).px(space.edge).gap(space.gap).itemsCenter();
    ui.text(c, title, .{ .size = type_size.value, .weight = .medium });
    ui.spacer(c);
    return row;
}

fn switchControl(c: *ui.Context, label: []const u8, on: bool) bool {
    ui.key(c, label);
    var value = on;
    return ui.toggle(c, "", &value);
}

pub const metrics = struct {
    pub const window_w: f64 = 360;
    pub const row_height: f32 = 44;
    pub const window_h: f64 = 2 * row_height + chrome.metrics.hairline + 2 * space.bar;
    pub const group_radius: f32 = 10;
};
