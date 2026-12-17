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

pub const max_error_bytes = 192;

pub const LoginError = struct {
    buf: [max_error_bytes]u8 = undefined,
    len: usize = 0,

    pub fn fromSlice(msg: []const u8) LoginError {
        var out: LoginError = .{};
        const n = @min(msg.len, out.buf.len);
        @memcpy(out.buf[0..n], msg[0..n]);
        out.len = n;
        return out;
    }

    pub fn slice(e: *const LoginError) []const u8 {
        return e.buf[0..e.len];
    }
};

pub const LoginUpdate = struct {
    status: LoginItem,
    err: ?LoginError = null,
};

pub const Request = enum {
    toggle_open_at_login,
    toggle_web_suggestions,
    open_login_items,
    dismiss_login_error,
    open_full_disk_access,
    request_accessibility,
    close,
};

pub const FocusTarget = enum {
    open_at_login,
    open_login_items,
    dismiss_login_error,
    web_suggestions,
    full_disk_access,
    accessibility,
};

pub const Settings = struct {
    login: LoginItem = .unavailable,
    login_error: ?LoginError = null,
    web_suggestions: bool = true,
    full_disk_access: bool = false,
    accessibility: bool = false,
    focused: ?FocusTarget = null,
    pending: ?Request = null,
    ctx: ?*anyopaque = null,
    on_request: *const fn (ctx: ?*anyopaque) void = noRequest,

    fn noRequest(_: ?*anyopaque) void {}

    pub fn view(s: *Settings) ui.View {
        return .init(s, draw);
    }

    pub fn applyLoginUpdate(s: *Settings, update: LoginUpdate) void {
        s.login = update.status;
        s.login_error = update.err;
    }

    pub fn clearLoginError(s: *Settings) void {
        s.login_error = null;
    }

    pub fn takePending(s: *Settings) ?Request {
        const r = s.pending orelse return null;
        s.pending = null;
        return r;
    }

    pub fn focusableTargets(s: *const Settings, buf: *[6]FocusTarget) []FocusTarget {
        var n: usize = 0;
        if (s.login != .unavailable) {
            buf[n] = .open_at_login;
            n += 1;
        }
        if (s.login == .needs_approval) {
            buf[n] = .open_login_items;
            n += 1;
        }
        if (s.login_error != null) {
            buf[n] = .dismiss_login_error;
            n += 1;
        }
        buf[n] = .web_suggestions;
        n += 1;
        buf[n] = .full_disk_access;
        n += 1;
        buf[n] = .accessibility;
        n += 1;
        return buf[0..n];
    }

    pub fn windowHeight(s: *const Settings) f32 {
        var h: f32 = metrics.base_window_h;
        switch (s.login) {
            .needs_approval => h += metrics.approval_subrow_h,
            .not_found => h += metrics.not_found_note_h,
            .off, .on, .unavailable => {},
        }
        if (s.login_error) |err| {
            const extra_lines: f32 = @floatFromInt(err.len / metrics.error_chars_per_line);
            h += metrics.error_banner_base_h + extra_lines * metrics.error_line_h;
        }
        return h;
    }

    fn ask(s: *Settings, r: Request) void {
        s.pending = r;
        s.on_request(s.ctx);
    }

    fn normalizeFocus(s: *Settings, targets: []const FocusTarget) void {
        const current = s.focused orelse return;
        if (std.mem.indexOfScalar(FocusTarget, targets, current) == null) {
            s.focused = if (targets.len > 0) targets[0] else null;
        }
    }

    fn moveFocus(s: *Settings, targets: []const FocusTarget, forward: bool) void {
        if (targets.len == 0) {
            s.focused = null;
            return;
        }
        if (s.focused) |current| {
            if (std.mem.indexOfScalar(FocusTarget, targets, current)) |idx| {
                const next_idx = if (forward)
                    (idx + 1) % targets.len
                else if (idx == 0)
                    targets.len - 1
                else
                    idx - 1;
                s.focused = targets[next_idx];
                return;
            }
        }
        s.focused = if (forward) targets[0] else targets[targets.len - 1];
    }

    fn activateFocused(s: *Settings) void {
        const target = s.focused orelse return;
        switch (target) {
            .open_at_login => if (s.login != .unavailable) s.ask(.toggle_open_at_login),
            .open_login_items => s.ask(.open_login_items),
            .dismiss_login_error => s.ask(.dismiss_login_error),
            .web_suggestions => s.ask(.toggle_web_suggestions),
            .full_disk_access => s.ask(.open_full_disk_access),
            .accessibility => s.ask(.request_accessibility),
        }
    }

    fn handleKeys(s: *Settings, c: *ui.Context) void {
        const S = ui.Shortcut;
        if (c.shortcut(.{ .key = S.escape }) or c.shortcut(.{ .key = 'w', .cmd = true }) or c.input.key == .escape) {
            s.ask(.close);
            return;
        }
        var target_buf: [6]FocusTarget = undefined;
        const targets = s.focusableTargets(&target_buf);
        s.normalizeFocus(targets);

        if (c.shortcut(.{ .key = S.tab }) or c.shortcut(.{ .key = S.down }) or (c.input.key == .tab and !c.input.shift) or c.input.key == .down) {
            s.moveFocus(targets, true);
            c.changed = true;
            return;
        }
        if (c.shortcut(.{ .key = S.tab, .shift = true }) or c.shortcut(.{ .key = S.up }) or (c.input.key == .tab and c.input.shift) or c.input.key == .up) {
            s.moveFocus(targets, false);
            c.changed = true;
            return;
        }
        if (c.shortcut(.{ .key = S.enter }) or c.shortcut(.{ .key = ' ' }) or c.input.key == .enter or std.mem.eql(u8, c.input.chars, " ")) {
            if (s.focused != null) {
                s.activateFocused();
                c.changed = true;
            }
        }
    }

    fn draw(s: *Settings, c: *ui.Context) void {
        s.handleKeys(c);
        const root = ui.div(c).column().sizeFull().px(space.bar).py(space.edge).gap(space.gap);
        defer root.end();

        {
            const general = section(c, "General");
            defer general.end();
            s.loginRow(c);
            chrome.divider(c, .across);
            s.suggestionsRow(c);
        }
        {
            const perms = section(c, "Permissions");
            defer perms.end();
            s.permissionRow(
                c,
                .full_disk_access,
                "Full Disk Access",
                "Allows Nanospot to search files across your home folder.",
                s.full_disk_access,
                "Open Full Disk Access",
                .open_full_disk_access,
            );
            chrome.divider(c, .across);
            s.permissionRow(
                c,
                .accessibility,
                "Accessibility",
                "Allows Clipboard History to paste directly into the active app.",
                s.accessibility,
                "Grant Accessibility",
                .request_accessibility,
            );
        }
        {
            const shortcuts = section(c, "Shortcuts");
            defer shortcuts.end();
            shortcutRow(c, "Search", &.{ "\u{2325}", "Space" });
            chrome.divider(c, .across);
            shortcutRow(c, "Clipboard History", &.{ "\u{2325}", "\u{21E7}", "C" });
        }
    }

    fn loginRow(s: *Settings, c: *ui.Context) void {
        const th = c.theme;
        const tone = chrome.tone(th);
        const block = ui.div(c).column().wFull();
        defer block.end();

        {
            const row = focusableRow(c, s.focused == .open_at_login);
            defer row.end();
            {
                const copy = ui.div(c).column().grow().gap(space.tight);
                defer copy.end();
                ui.text(c, "Open at login", .{ .size = type_size.value, .weight = .medium });
                const helper = switch (s.login) {
                    .unavailable => "Install Nanospot in /Applications to manage Open at login.",
                    .off, .on, .needs_approval, .not_found => "Launch Nanospot automatically when you sign in.",
                };
                ui.text(c, helper, .{ .size = type_size.chip, .color = tone.secondary, .wrap = true });
            }
            switch (s.login) {
                .unavailable => statusPill(c, "Unavailable", tone.secondary),
                .needs_approval => {
                    if (switchControl(c, "Open at login", true)) {
                        s.focused = .open_at_login;
                        s.ask(.toggle_open_at_login);
                    }
                },
                .off, .on, .not_found => {
                    if (switchControl(c, "Open at login", s.login == .on)) {
                        s.focused = .open_at_login;
                        s.ask(.toggle_open_at_login);
                    }
                },
            }
        }

        if (s.login == .needs_approval) {
            const sub = ui.div(c).row().wFull().px(space.edge).py(space.inset).gap(space.gap).itemsCenter()
                .bg(chrome.hue(th, .amber).alpha(chrome.fill.badge));
            defer sub.end();
            {
                const note = ui.div(c).column().grow().gap(space.tight);
                defer note.end();
                statusPill(c, "Needs Approval", chrome.hue(th, .amber));
                ui.text(c, "Approve Nanospot in System Settings \u{2192} Login Items to finish setup.", .{
                    .size = type_size.chip,
                    .color = tone.secondary,
                    .wrap = true,
                });
            }
            if (focusableButton(c, "Open Login Items", s.focused == .open_login_items)) {
                s.focused = .open_login_items;
                s.ask(.open_login_items);
            }
        } else if (s.login == .not_found) {
            const sub = ui.div(c).row().wFull().px(space.edge).pb(space.inset).gap(space.pad).itemsCenter();
            defer sub.end();
            statusPill(c, "Not Registered", chrome.hue(th, .cyan));
            ui.text(c, "Login item is not registered yet. Turn on to register Nanospot.", .{
                .size = type_size.chip,
                .color = tone.secondary,
                .wrap = true,
            });
        }

        if (s.login_error) |*err| {
            const wrap = ui.div(c).wFull().px(space.edge).pt(if (s.login == .needs_approval) space.pad else space.tight).pb(space.inset);
            defer wrap.end();
            const banner = ui.div(c).row().wFull().px(space.inset).py(space.pad).gap(space.gap).itemsCenter()
                .rounded(metrics.banner_radius).bg(th.danger.alpha(chrome.fill.badge))
                .border(th.danger.alpha(chrome.fill.divider)).borderW(chrome.metrics.hairline);
            defer banner.end();
            {
                const copy = ui.div(c).column().grow().gap(space.tight);
                defer copy.end();
                ui.text(c, "Could not update Open at login", .{ .size = type_size.chip, .weight = .semibold, .color = th.danger });
                if (err.len > 0) {
                    ui.text(c, err.slice(), .{ .size = type_size.chip, .color = tone.secondary, .wrap = true });
                }
                ui.text(c, "Try toggling again or check System Settings \u{2192} Login Items.", .{
                    .size = type_size.key_chip,
                    .color = tone.secondary,
                    .wrap = true,
                });
            }
            if (focusableButton(c, "Dismiss", s.focused == .dismiss_login_error)) {
                s.focused = .dismiss_login_error;
                s.ask(.dismiss_login_error);
            }
        }
    }

    fn suggestionsRow(s: *Settings, c: *ui.Context) void {
        const tone = chrome.tone(c.theme);
        const row = focusableRow(c, s.focused == .web_suggestions);
        defer row.end();
        {
            const copy = ui.div(c).column().grow().gap(space.tight);
            defer copy.end();
            ui.text(c, "Web suggestions", .{ .size = type_size.value, .weight = .medium });
            ui.text(c, "Sends typed search queries over the network to fetch web suggestions.", .{
                .size = type_size.chip,
                .color = tone.secondary,
                .wrap = true,
            });
        }
        if (switchControl(c, "Web suggestions", s.web_suggestions)) {
            s.focused = .web_suggestions;
            s.ask(.toggle_web_suggestions);
        }
    }

    fn permissionRow(
        s: *Settings,
        c: *ui.Context,
        target: FocusTarget,
        title: []const u8,
        detail: []const u8,
        granted: bool,
        action_label: []const u8,
        request: Request,
    ) void {
        const th = c.theme;
        const tone = chrome.tone(th);
        const row = focusableRow(c, s.focused == target);
        defer row.end();
        {
            const copy = ui.div(c).column().grow().gap(space.tight);
            defer copy.end();
            {
                const head = ui.div(c).row().gap(space.pad).itemsCenter();
                defer head.end();
                ui.text(c, title, .{ .size = type_size.value, .weight = .medium });
                statusPill(c, if (granted) "Granted" else "Not Granted", chrome.hue(th, if (granted) .green else .amber));
            }
            ui.text(c, detail, .{ .size = type_size.chip, .color = tone.secondary, .wrap = true });
        }
        if (focusableButton(c, action_label, s.focused == target)) {
            s.focused = target;
            s.ask(request);
        }
    }
};

const Section = struct {
    outer: ui.Div,
    box: ui.Div,

    fn end(sec: Section) void {
        sec.box.end();
        sec.outer.end();
    }
};

fn section(c: *ui.Context, title: []const u8) Section {
    const outer = ui.div(c).column().wFull().gap(space.snug);
    {
        const heading = ui.div(c).row().wFull().px(space.snug);
        defer heading.end();
        ui.text(c, title, .{ .size = type_size.chip, .weight = .semibold, .color = chrome.tone(c.theme).secondary });
    }
    return .{ .outer = outer, .box = groupBox(c) };
}

fn groupBox(c: *ui.Context) ui.Div {
    const th = c.theme;
    return ui.div(c).column().wFull().rounded(metrics.group_radius).bg(th.muted.alpha(chrome.fill.inspector))
        .border(chrome.outline(th)).borderW(chrome.metrics.hairline).clip();
}

fn focusableRow(c: *ui.Context, focused: bool) ui.Div {
    const th = c.theme;
    return ui.div(c).row().wFull().px(space.edge).py(space.inset).gap(space.gap).itemsCenter()
        .rounded(metrics.focus_radius)
        .bg(if (focused) th.accent.alpha(chrome.fill.badge) else th.accent.alpha(0))
        .border(if (focused) th.accent else th.accent.alpha(0))
        .borderW(metrics.focus_border);
}

fn focusableButton(c: *ui.Context, title: []const u8, focused: bool) bool {
    const th = c.theme;
    const ring = ui.div(c).rounded(metrics.button_ring_radius).p(space.tight)
        .border(if (focused) th.accent else th.accent.alpha(0))
        .borderW(metrics.focus_border);
    defer ring.end();
    ui.key(c, title);
    return ui.button(c, title, .{ .size = type_size.chip }).clicked;
}

fn statusPill(c: *ui.Context, label: []const u8, color: ui.Color) void {
    const pill = ui.div(c).row().px(space.pad).py(space.tight).roundedFull().bg(color.alpha(chrome.fill.tile)).itemsCenter();
    defer pill.end();
    ui.text(c, label, .{ .size = type_size.key_chip, .weight = .semibold, .color = color });
}

fn shortcutRow(c: *ui.Context, title: []const u8, keys: []const []const u8) void {
    const row = ui.div(c).row().wFull().px(space.edge).py(space.inset).gap(space.gap).itemsCenter();
    defer row.end();
    ui.text(c, title, .{ .size = type_size.value, .weight = .medium });
    ui.spacer(c);
    const chips = ui.div(c).row().gap(space.snug).itemsCenter();
    defer chips.end();
    for (keys) |k| chrome.keyChip(c, .{ .label = k });
}

fn switchControl(c: *ui.Context, label: []const u8, on: bool) bool {
    ui.key(c, label);
    var value = on;
    const state_label = if (on) "On" else "Off";
    const toggled = ui.toggle(c, state_label, &value);
    if (c.a11y_items.items.len > 0) {
        const item = &c.a11y_items.items[c.a11y_items.items.len - 1];
        if (item.role == .switch_toggle) {
            item.label = c.alloc().dupe(u8, label) catch label;
            item.value = state_label;
        }
    }
    return toggled;
}

pub const metrics = struct {
    pub const window_w: f64 = 480;
    pub const row_height: f32 = 56;
    pub const base_window_h: f32 = 472;
    pub const window_h: f64 = base_window_h;
    pub const min_window_h: f64 = base_window_h;
    pub const approval_subrow_h: f32 = 72;
    pub const not_found_note_h: f32 = 36;
    pub const error_banner_base_h: f32 = 84;
    pub const error_line_h: f32 = 18;
    pub const error_chars_per_line: usize = 46;
    pub const group_radius: f32 = 10;
    pub const focus_radius: f32 = 8;
    pub const button_ring_radius: f32 = 10;
    pub const banner_radius: f32 = 8;
    pub const focus_border: f32 = 2;
};
