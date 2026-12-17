const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const chrome = @import("chrome.zig");
const space = chrome.space;
const type_size = chrome.type_size;
const Rect = @import("permission.zig").Rect;

pub const open_at_login_key = "open_at_login";
pub const web_suggestions_key = "web_suggestions";
pub const search_hotkey_key = "hotkey_search";
pub const clipboard_hotkey_key = "hotkey_clipboard";

pub const max_message_bytes = 256;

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

pub const Tab = enum(u8) {
    general = 0,
    shortcuts = 1,
    permissions = 2,

    pub const all = [_]Tab{ .general, .shortcuts, .permissions };

    pub fn title(tab: Tab) []const u8 {
        return switch (tab) {
            .general => "General",
            .shortcuts => "Shortcuts",
            .permissions => "Permissions",
        };
    }

    pub fn symbol(tab: Tab) []const u8 {
        return switch (tab) {
            .general => "gearshape",
            .shortcuts => "keyboard",
            .permissions => "lock.shield",
        };
    }
};

pub const HotKeySlot = enum {
    search,
    clipboard,

    pub fn title(slot: HotKeySlot) []const u8 {
        return switch (slot) {
            .search => "Search",
            .clipboard => "Clipboard History",
        };
    }
};

pub const HotKeyBinding = struct {
    key_code: u32,
    key: u21,
    cmd: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub const default_search: HotKeyBinding = .{
        .key_code = 49,
        .key = ' ',
        .alt = true,
    };

    pub const default_clipboard: HotKeyBinding = .{
        .key_code = 8,
        .key = 'c',
        .alt = true,
        .shift = true,
    };

    pub fn eql(a: HotKeyBinding, b: HotKeyBinding) bool {
        return a.key_code == b.key_code and
            a.key == b.key and
            a.cmd == b.cmd and
            a.ctrl == b.ctrl and
            a.alt == b.alt and
            a.shift == b.shift;
    }

    pub fn hasRequiredModifier(b: HotKeyBinding) bool {
        return b.cmd or b.ctrl or b.alt;
    }

    pub fn fromShortcut(sc: ui.Shortcut) ?HotKeyBinding {
        const S = ui.Shortcut;
        if (sc.key == S.escape or sc.key == 0) return null;
        if (!sc.cmd and !sc.ctrl and !sc.alt) return null;
        const normalized: u21 = if (sc.key < 128) std.ascii.toLower(@intCast(sc.key)) else sc.key;
        const code = carbonKeyCode(normalized) orelse return null;
        return .{
            .key_code = code,
            .key = normalized,
            .cmd = sc.cmd,
            .ctrl = sc.ctrl,
            .alt = sc.alt,
            .shift = sc.shift,
        };
    }

    pub fn formatDisplay(b: HotKeyBinding, buf: []u8) []const u8 {
        var pos: usize = 0;
        var any = false;
        if (b.ctrl) {
            pos = appendBytes(buf, pos, "⌃");
            any = true;
        }
        if (b.alt) {
            if (any) pos = appendBytes(buf, pos, " ");
            pos = appendBytes(buf, pos, "⌥");
            any = true;
        }
        if (b.shift) {
            if (any) pos = appendBytes(buf, pos, " ");
            pos = appendBytes(buf, pos, "⇧");
            any = true;
        }
        if (b.cmd) {
            if (any) pos = appendBytes(buf, pos, " ");
            pos = appendBytes(buf, pos, "⌘");
            any = true;
        }
        if (any) pos = appendBytes(buf, pos, " ");
        if (b.key == ' ') {
            pos = appendBytes(buf, pos, "Space");
        } else if (b.key == '\t') {
            pos = appendBytes(buf, pos, "Tab");
        } else if (b.key >= 'a' and b.key <= 'z') {
            pos = appendByte(buf, pos, std.ascii.toUpper(@intCast(b.key)));
        } else if (b.key < 128) {
            pos = appendByte(buf, pos, @intCast(b.key));
        } else {
            return "";
        }
        return buf[0..pos];
    }

    pub fn formatStored(b: HotKeyBinding, buf: []u8) []const u8 {
        var pos: usize = 0;
        if (b.ctrl) pos = appendBytes(buf, pos, "ctrl+");
        if (b.alt) pos = appendBytes(buf, pos, "alt+");
        if (b.shift) pos = appendBytes(buf, pos, "shift+");
        if (b.cmd) pos = appendBytes(buf, pos, "cmd+");
        if (b.key == ' ') {
            pos = appendBytes(buf, pos, "space");
        } else if (b.key == '\t') {
            pos = appendBytes(buf, pos, "tab");
        } else if (b.key < 128) {
            pos = appendByte(buf, pos, std.ascii.toLower(@intCast(b.key)));
        } else {
            return "";
        }
        return buf[0..pos];
    }

    pub fn parseStored(raw: ?[]const u8) ?HotKeyBinding {
        const text = raw orelse return null;
        if (text.len == 0) return null;
        const sc = ui.Shortcut.parse(text) orelse return null;
        return fromShortcut(sc);
    }
};

pub fn carbonKeyCode(key: u21) ?u32 {
    return switch (key) {
        'a' => 0,
        's' => 1,
        'd' => 2,
        'f' => 3,
        'h' => 4,
        'g' => 5,
        'z' => 6,
        'x' => 7,
        'c' => 8,
        'v' => 9,
        'b' => 11,
        'q' => 12,
        'w' => 13,
        'e' => 14,
        'r' => 15,
        'y' => 16,
        't' => 17,
        '1' => 18,
        '2' => 19,
        '3' => 20,
        '4' => 21,
        '6' => 22,
        '5' => 23,
        '=' => 24,
        '9' => 25,
        '7' => 26,
        '-' => 27,
        '8' => 28,
        '0' => 29,
        ']' => 30,
        'o' => 31,
        'u' => 32,
        '[' => 33,
        'i' => 34,
        'p' => 35,
        'l' => 37,
        'j' => 38,
        '\'' => 39,
        'k' => 40,
        ';' => 41,
        '\\' => 42,
        ',' => 43,
        '/' => 44,
        'n' => 45,
        'm' => 46,
        '.' => 47,
        '\t' => 48,
        ' ' => 49,
        '`' => 50,
        else => null,
    };
}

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

pub const FocusTarget = enum {
    tab_bar,
    open_at_login,
    open_login_items,
    web_suggestions,
    search_shortcut,
    clipboard_shortcut,
    reset_shortcuts,
    grant_full_disk_access,
    open_full_disk_access,
    prompt_accessibility,
};

pub const Request = enum {
    toggle_open_at_login,
    toggle_web_suggestions,
    open_login_items,
    update_search_hotkey,
    update_clipboard_hotkey,
    reset_hotkeys,
    grant_full_disk_access,
    open_full_disk_access_settings,
    prompt_accessibility,
    close,
};

pub const Settings = struct {
    tab: Tab = .general,
    focus: FocusTarget = .tab_bar,
    login: LoginItem = .unavailable,
    login_error_buf: [max_message_bytes]u8 = undefined,
    login_error_len: usize = 0,
    web_suggestions: bool = true,
    search_hotkey: HotKeyBinding = HotKeyBinding.default_search,
    clipboard_hotkey: HotKeyBinding = HotKeyBinding.default_clipboard,
    search_conflict_buf: [max_message_bytes]u8 = undefined,
    search_conflict_len: usize = 0,
    clipboard_conflict_buf: [max_message_bytes]u8 = undefined,
    clipboard_conflict_len: usize = 0,
    recording: ?HotKeySlot = null,
    shortcut_notice_buf: [max_message_bytes]u8 = undefined,
    shortcut_notice_len: usize = 0,
    full_disk_access: bool = false,
    accessibility: bool = false,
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

    pub fn loginError(s: *const Settings) ?[]const u8 {
        if (s.login_error_len == 0) return null;
        return s.login_error_buf[0..s.login_error_len];
    }

    pub fn setLoginError(s: *Settings, msg: ?[]const u8) void {
        s.login_error_len = copyMessage(&s.login_error_buf, msg);
    }

    pub fn hotkeyConflict(s: *const Settings, slot: HotKeySlot) ?[]const u8 {
        return switch (slot) {
            .search => if (s.search_conflict_len == 0) null else s.search_conflict_buf[0..s.search_conflict_len],
            .clipboard => if (s.clipboard_conflict_len == 0) null else s.clipboard_conflict_buf[0..s.clipboard_conflict_len],
        };
    }

    pub fn setHotkeyConflict(s: *Settings, slot: HotKeySlot, msg: ?[]const u8) void {
        switch (slot) {
            .search => s.search_conflict_len = copyMessage(&s.search_conflict_buf, msg),
            .clipboard => s.clipboard_conflict_len = copyMessage(&s.clipboard_conflict_buf, msg),
        }
    }

    pub fn shortcutNotice(s: *const Settings) ?[]const u8 {
        if (s.shortcut_notice_len == 0) return null;
        return s.shortcut_notice_buf[0..s.shortcut_notice_len];
    }

    fn setShortcutNotice(s: *Settings, msg: ?[]const u8) void {
        s.shortcut_notice_len = copyMessage(&s.shortcut_notice_buf, msg);
    }

    fn ask(s: *Settings, r: Request) void {
        s.pending = r;
        s.on_request(s.ctx);
    }

    fn switchTab(s: *Settings, next: Tab) void {
        s.recording = null;
        s.setShortcutNotice(null);
        s.tab = next;
        s.focus = .tab_bar;
    }

    fn beginRecording(s: *Settings, slot: HotKeySlot) void {
        s.recording = slot;
        s.focus = recorderTarget(slot);
        s.setShortcutNotice(null);
    }

    fn cancelRecording(s: *Settings) void {
        if (s.recording) |slot| {
            s.focus = recorderTarget(slot);
        }
        s.recording = null;
        s.setShortcutNotice(null);
    }

    fn resetShortcuts(s: *Settings) void {
        s.recording = null;
        s.search_hotkey = HotKeyBinding.default_search;
        s.clipboard_hotkey = HotKeyBinding.default_clipboard;
        s.setHotkeyConflict(.search, null);
        s.setHotkeyConflict(.clipboard, null);
        s.setShortcutNotice(null);
        s.focus = .reset_shortcuts;
        s.ask(.reset_hotkeys);
    }

    fn focusableTargets(s: *const Settings, buf: *[8]FocusTarget) []const FocusTarget {
        var n: usize = 0;
        buf[n] = .tab_bar;
        n += 1;
        switch (s.tab) {
            .general => {
                if (s.login != .unavailable) {
                    buf[n] = .open_at_login;
                    n += 1;
                }
                if (s.login == .needs_approval) {
                    buf[n] = .open_login_items;
                    n += 1;
                }
                buf[n] = .web_suggestions;
                n += 1;
            },
            .shortcuts => {
                buf[n] = .search_shortcut;
                n += 1;
                buf[n] = .clipboard_shortcut;
                n += 1;
                buf[n] = .reset_shortcuts;
                n += 1;
            },
            .permissions => {
                if (!s.full_disk_access) {
                    buf[n] = .grant_full_disk_access;
                    n += 1;
                }
                buf[n] = .open_full_disk_access;
                n += 1;
                buf[n] = .prompt_accessibility;
                n += 1;
            },
        }
        return buf[0..n];
    }

    fn clampFocus(s: *Settings) void {
        var buf: [8]FocusTarget = undefined;
        const targets = s.focusableTargets(&buf);
        if (std.mem.indexOfScalar(FocusTarget, targets, s.focus) == null) {
            s.focus = .tab_bar;
        }
    }

    fn moveFocus(s: *Settings, forward: bool) void {
        var buf: [8]FocusTarget = undefined;
        const targets = s.focusableTargets(&buf);
        const idx = std.mem.indexOfScalar(FocusTarget, targets, s.focus) orelse 0;
        s.focus = if (forward)
            targets[(idx + 1) % targets.len]
        else if (idx == 0)
            targets[targets.len - 1]
        else
            targets[idx - 1];
    }

    fn activateFocused(s: *Settings) void {
        switch (s.focus) {
            .tab_bar => {},
            .open_at_login => if (s.login != .unavailable) s.ask(.toggle_open_at_login),
            .open_login_items => s.ask(.open_login_items),
            .web_suggestions => s.ask(.toggle_web_suggestions),
            .search_shortcut => s.beginRecording(.search),
            .clipboard_shortcut => s.beginRecording(.clipboard),
            .reset_shortcuts => s.resetShortcuts(),
            .grant_full_disk_access => s.ask(.grant_full_disk_access),
            .open_full_disk_access => s.ask(.open_full_disk_access_settings),
            .prompt_accessibility => s.ask(.prompt_accessibility),
        }
    }

    fn handleRecordingInput(s: *Settings, c: *ui.Context) void {
        const slot = s.recording orelse return;
        if (pressedEscape(c)) {
            s.cancelRecording();
            return;
        }
        if (c.input.shortcut) |sc| {
            c.shortcut_taken = true;
            c.changed = true;
            c.input.shortcut = null;
            s.applyRecordedShortcut(slot, sc);
            return;
        }
        if (c.input.chars.len > 0 or c.input.key != null) {
            c.changed = true;
            s.setShortcutNotice("Include ⌘, ⌥, or ⌃ with a key.");
        }
    }

    fn applyRecordedShortcut(s: *Settings, slot: HotKeySlot, sc: ui.Shortcut) void {
        const binding = HotKeyBinding.fromShortcut(sc) orelse {
            s.setShortcutNotice("Include ⌘, ⌥, or ⌃ with a key.");
            return;
        };
        const other = switch (slot) {
            .search => s.clipboard_hotkey,
            .clipboard => s.search_hotkey,
        };
        if (binding.eql(other)) {
            const other_name = switch (slot) {
                .search => HotKeySlot.clipboard.title(),
                .clipboard => HotKeySlot.search.title(),
            };
            var msg_buf: [max_message_bytes]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "Already assigned to {s}.", .{other_name}) catch "Shortcut already assigned.";
            s.setShortcutNotice(msg);
            return;
        }
        switch (slot) {
            .search => {
                s.search_hotkey = binding;
                s.setHotkeyConflict(.search, null);
                s.recording = null;
                s.setShortcutNotice(null);
                s.focus = .search_shortcut;
                s.ask(.update_search_hotkey);
            },
            .clipboard => {
                s.clipboard_hotkey = binding;
                s.setHotkeyConflict(.clipboard, null);
                s.recording = null;
                s.setShortcutNotice(null);
                s.focus = .clipboard_shortcut;
                s.ask(.update_clipboard_hotkey);
            },
        }
    }

    fn handleKeyboard(s: *Settings, c: *ui.Context) void {
        if (s.recording != null) {
            s.handleRecordingInput(c);
            return;
        }
        s.clampFocus();
        if (pressedEscape(c) or c.shortcut(.{ .key = 'w', .cmd = true })) {
            s.ask(.close);
            return;
        }
        if (c.shortcut(.{ .key = '1', .cmd = true })) {
            s.switchTab(.general);
            return;
        }
        if (c.shortcut(.{ .key = '2', .cmd = true })) {
            s.switchTab(.shortcuts);
            return;
        }
        if (c.shortcut(.{ .key = '3', .cmd = true })) {
            s.switchTab(.permissions);
            return;
        }
        if (s.focus == .tab_bar) {
            if (pressedLeft(c)) {
                const idx = @backingInt(s.tab);
                s.switchTab(Tab.all[(idx + Tab.all.len - 1) % Tab.all.len]);
                return;
            }
            if (pressedRight(c)) {
                const idx = @backingInt(s.tab);
                s.switchTab(Tab.all[(idx + 1) % Tab.all.len]);
                return;
            }
        }
        if (pressedBackTab(c) or pressedUp(c)) {
            s.moveFocus(false);
            c.changed = true;
            return;
        }
        if (pressedTab(c) or pressedDown(c)) {
            s.moveFocus(true);
            c.changed = true;
            return;
        }
        if (pressedActivate(c)) {
            s.activateFocused();
            c.changed = true;
        }
    }

    fn draw(s: *Settings, c: *ui.Context) void {
        s.handleKeyboard(c);
        const root = ui.div(c).column().sizeFull().px(space.bar).py(space.edge).gap(space.edge);
        defer root.end();
        s.tabBar(c);
        switch (s.tab) {
            .general => s.generalPane(c),
            .shortcuts => s.shortcutsPane(c),
            .permissions => s.permissionsPane(c),
        }
    }

    fn tabBar(s: *Settings, c: *ui.Context) void {
        const th = c.theme;
        const focused = s.focus == .tab_bar;
        const bar = ui.div(c).row().wFull().p(space.tight).gap(space.tight)
            .rounded(metrics.tab_bar_radius).bg(th.muted.alpha(chrome.fill.badge))
            .border(if (focused) chrome.hue(th, .blue) else chrome.outline(th))
            .borderW(if (focused) metrics.focus_border else chrome.metrics.hairline);
        defer bar.end();

        for (Tab.all) |tab| {
            const active = s.tab == tab;
            ui.key(c, tab.title());
            const item = ui.div(c).row().grow().h(metrics.tab_height).px(space.inset).gap(space.snug)
                .center().rounded(metrics.tab_radius).control();
            defer item.end();
            const it = c.interact(item.index, .{});
            c.addA11y(item.index, .radio_button, tab.title(), "", active, true);
            if (active) {
                _ = item.bg(th.surface);
            } else {
                _ = item.bg(th.text.alpha(chrome.pointerAlpha(0, it)));
            }
            if (it.clicked) {
                c.changed = true;
                s.switchTab(tab);
            }
            const fg = if (active) th.text else chrome.tone(th).secondary;
            ui.icon(c, tab.symbol(), .{ .size = type_size.chip, .weight = if (active) .semibold else .regular, .color = fg });
            ui.text(c, tab.title(), .{ .size = type_size.value, .weight = if (active) .semibold else .medium, .color = fg });
        }
    }

    fn generalPane(s: *Settings, c: *ui.Context) void {
        const pane = ui.div(c).column().wFull().gap(space.gap);
        defer pane.end();

        {
            const group = groupBox(c);
            defer group.end();
            s.loginRow(c);
            if (s.login == .needs_approval) {
                chrome.divider(c, .across);
                s.loginApprovalSubRow(c);
            }
            chrome.divider(c, .across);
            s.suggestionsRow(c);
        }

        if (s.loginError()) |err_msg| {
            alertBanner(c, .red, "Could not update Open at login", err_msg);
        }
    }

    fn loginRow(s: *Settings, c: *ui.Context) void {
        const focused = s.focus == .open_at_login;
        const container = focusedRowContainer(c, focused);
        defer container.end();

        {
            const row = ui.div(c).row().wFull().h(metrics.row_height).px(space.edge).gap(space.gap).itemsCenter();
            defer row.end();
            ui.text(c, "Open at login", .{ .size = type_size.value, .weight = .medium });
            ui.spacer(c);
            switch (s.login) {
                .unavailable => statusPill(c, "Unavailable", chrome.tone(c.theme).secondary),
                .needs_approval => {
                    if (switchControl(c, "Open at login", true)) {
                        s.focus = .open_at_login;
                        s.ask(.toggle_open_at_login);
                    }
                },
                .off, .on, .not_found => {
                    if (switchControl(c, "Open at login", s.login == .on)) {
                        s.focus = .open_at_login;
                        s.ask(.toggle_open_at_login);
                    }
                },
            }
        }

        const helper: []const u8 = switch (s.login) {
            .off => "Start Nanospot automatically when you log in.",
            .on => "Nanospot starts automatically when you log in.",
            .needs_approval => "Waiting for approval in System Settings.",
            .not_found => "App bundle not found by Login Items. Move Nanospot.app to Applications.",
            .unavailable => "Unavailable outside the installed app bundle.",
        };
        const helper_color = switch (s.login) {
            .not_found, .needs_approval => chrome.hue(c.theme, .amber),
            else => chrome.tone(c.theme).secondary,
        };
        const sub = ui.div(c).row().wFull().px(space.edge).pb(space.inset);
        defer sub.end();
        ui.text(c, helper, .{ .size = type_size.chip, .color = helper_color, .wrap = true });
    }

    fn loginApprovalSubRow(s: *Settings, c: *ui.Context) void {
        const focused = s.focus == .open_login_items;
        const container = focusedRowContainer(c, focused);
        defer container.end();

        const row = ui.div(c).row().wFull().px(space.edge).py(space.inset).gap(space.gap).itemsCenter();
        defer row.end();
        const col = ui.div(c).column().grow().gap(space.tight);
        ui.text(c, "Approval required", .{ .size = type_size.body, .weight = .medium });
        ui.text(c, "Allow Nanospot in System Settings → Login Items.", .{ .size = type_size.chip, .color = chrome.tone(c.theme).secondary, .wrap = true });
        col.end();
        if (ui.button(c, "Open Login Items", .{ .size = type_size.chip }).clicked) {
            s.focus = .open_login_items;
            s.ask(.open_login_items);
        }
    }

    fn suggestionsRow(s: *Settings, c: *ui.Context) void {
        const focused = s.focus == .web_suggestions;
        const container = focusedRowContainer(c, focused);
        defer container.end();

        {
            const row = ui.div(c).row().wFull().h(metrics.row_height).px(space.edge).gap(space.gap).itemsCenter();
            defer row.end();
            ui.text(c, "Web suggestions", .{ .size = type_size.value, .weight = .medium });
            ui.spacer(c);
            if (switchControl(c, "Web suggestions", s.web_suggestions)) {
                s.focus = .web_suggestions;
                s.ask(.toggle_web_suggestions);
            }
        }
        const sub = ui.div(c).row().wFull().px(space.edge).pb(space.inset);
        defer sub.end();
        ui.text(c, "Sends search queries over the network to fetch suggestions.", .{ .size = type_size.chip, .color = chrome.tone(c.theme).secondary, .wrap = true });
    }

    fn shortcutsPane(s: *Settings, c: *ui.Context) void {
        const pane = ui.div(c).column().wFull().gap(space.gap);
        defer pane.end();

        {
            const group = groupBox(c);
            defer group.end();
            s.shortcutRow(c, .search, "Open the search panel from anywhere.", s.search_hotkey);
            chrome.divider(c, .across);
            s.shortcutRow(c, .clipboard, "Open clipboard history from anywhere.", s.clipboard_hotkey);
        }

        if (s.shortcutNotice()) |notice| {
            alertBanner(c, .amber, "Invalid shortcut", notice);
        } else if (s.hotkeyConflict(.search)) |msg| {
            alertBanner(c, .red, "Search shortcut conflict", msg);
        } else if (s.hotkeyConflict(.clipboard)) |msg| {
            alertBanner(c, .red, "Clipboard History shortcut conflict", msg);
        }

        const footer = ui.div(c).row().wFull().itemsCenter();
        defer footer.end();
        ui.text(c, "Press Return or click a shortcut to record.", .{ .size = type_size.chip, .color = chrome.tone(c.theme).secondary });
        ui.spacer(c);
        const reset_focused = s.focus == .reset_shortcuts;
        const reset_wrap = ui.div(c).rounded(metrics.focus_radius)
            .border(if (reset_focused) chrome.hue(c.theme, .blue) else chrome.tone(c.theme).ink.alpha(0))
            .borderW(if (reset_focused) metrics.focus_border else chrome.metrics.hairline);
        defer reset_wrap.end();
        if (ui.button(c, "Reset to Defaults", .{ .size = type_size.chip }).clicked) {
            s.resetShortcuts();
        }
    }

    fn shortcutRow(s: *Settings, c: *ui.Context, slot: HotKeySlot, subtitle: []const u8, binding: HotKeyBinding) void {
        const th = c.theme;
        const target = recorderTarget(slot);
        const focused = s.focus == target;
        const is_recording = s.recording == slot;
        const has_conflict = s.hotkeyConflict(slot) != null;

        const container = focusedRowContainer(c, focused or is_recording);
        defer container.end();

        const row = ui.div(c).row().wFull().px(space.edge).py(space.inset).gap(space.gap).itemsCenter();
        defer row.end();

        {
            const col = ui.div(c).column().grow().gap(space.tight);
            defer col.end();
            ui.text(c, slot.title(), .{ .size = type_size.value, .weight = .medium });
            ui.text(c, subtitle, .{ .size = type_size.chip, .color = chrome.tone(th).secondary, .wrap = true });
        }

        var key_buf: [32]u8 = undefined;
        const display = if (is_recording) "Press shortcut\u{2026}" else binding.formatDisplay(&key_buf);
        const pill_label = c.print("{s}", .{display});
        ui.key(c, slot.title());
        const pill = ui.div(c).row().minW(metrics.recorder_min_w).h(metrics.recorder_height).px(space.inset)
            .center().rounded(metrics.recorder_radius).control();
        defer pill.end();
        const it = c.interact(pill.index, .{});
        c.addA11y(pill.index, .button, slot.title(), pill_label, is_recording, true);

        const accent = chrome.hue(th, .blue);
        const border_color = if (is_recording)
            accent
        else if (has_conflict)
            chrome.hue(th, .red)
        else
            chrome.outline(th);
        const bg_color = if (is_recording)
            accent.alpha(chrome.fill.card)
        else
            th.surface.alpha(if (it.hovered) 1 else 0.85);
        _ = pill.bg(bg_color).border(border_color).borderW(if (is_recording) metrics.focus_border else chrome.metrics.hairline);

        if (it.clicked) {
            c.changed = true;
            if (is_recording) s.cancelRecording() else s.beginRecording(slot);
        }

        ui.text(c, pill_label, .{
            .size = type_size.body,
            .weight = .semibold,
            .color = if (is_recording) accent else if (has_conflict) chrome.hue(th, .red) else th.text,
        });
    }

    fn permissionsPane(s: *Settings, c: *ui.Context) void {
        const pane = ui.div(c).column().wFull().gap(space.gap);
        defer pane.end();

        {
            const group = groupBox(c);
            defer group.end();
            s.fullDiskAccessRow(c);
            chrome.divider(c, .across);
            s.accessibilityRow(c);
        }

        ui.text(c, "Statuses refresh automatically when you return to Settings.", .{
            .size = type_size.chip,
            .color = chrome.tone(c.theme).secondary,
            .wrap = true,
        });
    }

    fn fullDiskAccessRow(s: *Settings, c: *ui.Context) void {
        const th = c.theme;
        const focused = s.focus == .grant_full_disk_access or s.focus == .open_full_disk_access;
        const container = focusedRowContainer(c, focused);
        defer container.end();

        const block = ui.div(c).column().wFull().px(space.edge).py(space.inset).gap(space.pad);
        defer block.end();

        {
            const head = ui.div(c).row().wFull().gap(space.gap).itemsCenter();
            defer head.end();
            ui.text(c, "Full Disk Access", .{ .size = type_size.value, .weight = .medium });
            ui.spacer(c);
            statusPill(c, if (s.full_disk_access) "Granted" else "Not Granted", chrome.hue(th, if (s.full_disk_access) .green else .amber));
        }

        ui.text(c, "Allows Nanospot to index and search files across your Mac.", .{
            .size = type_size.chip,
            .color = chrome.tone(th).secondary,
            .wrap = true,
        });

        const actions = ui.div(c).row().wFull().gap(space.pad).itemsCenter();
        defer actions.end();
        if (!s.full_disk_access) {
            const grant_focused = s.focus == .grant_full_disk_access;
            const wrap = focusButtonWrap(c, grant_focused);
            if (ui.button(c, "Grant Access", .{ .variant = .primary, .size = type_size.chip }).clicked) {
                s.focus = .grant_full_disk_access;
                s.ask(.grant_full_disk_access);
            }
            wrap.end();
        }
        {
            const open_focused = s.focus == .open_full_disk_access;
            const wrap = focusButtonWrap(c, open_focused);
            if (ui.button(c, "Open Settings", .{ .size = type_size.chip }).clicked) {
                s.focus = .open_full_disk_access;
                s.ask(.open_full_disk_access_settings);
            }
            wrap.end();
        }
    }

    fn accessibilityRow(s: *Settings, c: *ui.Context) void {
        const th = c.theme;
        const focused = s.focus == .prompt_accessibility;
        const container = focusedRowContainer(c, focused);
        defer container.end();

        const block = ui.div(c).column().wFull().px(space.edge).py(space.inset).gap(space.pad);
        defer block.end();

        {
            const head = ui.div(c).row().wFull().gap(space.gap).itemsCenter();
            defer head.end();
            ui.text(c, "Accessibility", .{ .size = type_size.value, .weight = .medium });
            ui.spacer(c);
            statusPill(c, if (s.accessibility) "Granted" else "Not Granted", chrome.hue(th, if (s.accessibility) .green else .amber));
        }

        ui.text(c, "Allows Nanospot to paste clipboard history items into the active app.", .{
            .size = type_size.chip,
            .color = chrome.tone(th).secondary,
            .wrap = true,
        });

        const actions = ui.div(c).row().wFull().gap(space.pad).itemsCenter();
        defer actions.end();
        const wrap = focusButtonWrap(c, focused);
        const btn_title = if (s.accessibility) "Open Accessibility" else "Request Accessibility";
        if (ui.button(c, btn_title, .{ .variant = if (s.accessibility) .secondary else .primary, .size = type_size.chip }).clicked) {
            s.focus = .prompt_accessibility;
            s.ask(.prompt_accessibility);
        }
        wrap.end();
    }
};

fn recorderTarget(slot: HotKeySlot) FocusTarget {
    return switch (slot) {
        .search => .search_shortcut,
        .clipboard => .clipboard_shortcut,
    };
}

fn copyMessage(buf: *[max_message_bytes]u8, msg: ?[]const u8) usize {
    const m = msg orelse return 0;
    const n = @min(m.len, buf.len);
    @memcpy(buf[0..n], m[0..n]);
    return n;
}

fn appendBytes(buf: []u8, pos: usize, s: []const u8) usize {
    const avail = buf.len -| pos;
    const n = @min(s.len, avail);
    @memcpy(buf[pos .. pos + n], s[0..n]);
    return pos + n;
}

fn appendByte(buf: []u8, pos: usize, b: u8) usize {
    if (pos >= buf.len) return pos;
    buf[pos] = b;
    return pos + 1;
}

fn pressedEscape(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.escape })) return true;
    if (c.input.key == .escape) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedTab(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.tab })) return true;
    if (c.input.key == .tab and !c.input.shift) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedBackTab(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.tab, .shift = true })) return true;
    if (c.input.key == .tab and c.input.shift) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedUp(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.up })) return true;
    if (c.input.key == .up) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedDown(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.down })) return true;
    if (c.input.key == .down) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedLeft(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.left })) return true;
    if (c.input.key == .left) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedRight(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.right })) return true;
    if (c.input.key == .right) {
        c.input.key = null;
        return true;
    }
    return false;
}

fn pressedActivate(c: *ui.Context) bool {
    const S = ui.Shortcut;
    if (c.shortcut(.{ .key = S.enter }) or c.shortcut(.{ .key = ' ' })) return true;
    if (c.input.key == .enter) {
        c.input.key = null;
        return true;
    }
    if (std.mem.eql(u8, c.input.chars, " ")) {
        c.input.chars = "";
        return true;
    }
    return false;
}

fn groupBox(c: *ui.Context) ui.Div {
    const th = c.theme;
    return ui.div(c).column().wFull().rounded(metrics.group_radius).bg(th.muted.alpha(chrome.fill.inspector))
        .border(chrome.outline(th)).borderW(chrome.metrics.hairline).clip();
}

fn focusedRowContainer(c: *ui.Context, focused: bool) ui.Div {
    const th = c.theme;
    const accent = chrome.hue(th, .blue);
    return ui.div(c).column().wFull()
        .bg(if (focused) accent.alpha(chrome.fill.badge) else chrome.tone(th).ink.alpha(0));
}

fn focusButtonWrap(c: *ui.Context, focused: bool) ui.Div {
    const th = c.theme;
    return ui.div(c).rounded(metrics.focus_radius)
        .border(if (focused) chrome.hue(th, .blue) else chrome.tone(th).ink.alpha(0))
        .borderW(if (focused) metrics.focus_border else chrome.metrics.hairline);
}

fn statusPill(c: *ui.Context, label: []const u8, color: ui.Color) void {
    const pill = ui.div(c).row().px(space.pad).py(space.tight).roundedFull().bg(color.alpha(chrome.fill.card));
    defer pill.end();
    ui.text(c, label, .{ .size = type_size.key_chip, .weight = .semibold, .color = color });
}

fn alertBanner(c: *ui.Context, h: chrome.Hue, title: []const u8, detail: []const u8) void {
    const color = chrome.hue(c.theme, h);
    const box = ui.div(c).row().wFull().px(space.inset).py(space.pad).gap(space.pad).itemsCenter()
        .rounded(metrics.banner_radius).bg(color.alpha(chrome.fill.card))
        .border(color.alpha(chrome.fill.divider)).borderW(chrome.metrics.hairline);
    defer box.end();
    ui.icon(c, "exclamationmark.triangle.fill", .{ .size = type_size.value, .weight = .semibold, .color = color });
    const col = ui.div(c).column().grow().gap(space.hair);
    defer col.end();
    ui.text(c, title, .{ .size = type_size.body, .weight = .semibold, .color = color });
    ui.text(c, detail, .{ .size = type_size.chip, .color = c.theme.text, .wrap = true });
}

fn switchControl(c: *ui.Context, label: []const u8, on: bool) bool {
    ui.key(c, label);
    const box = ui.div(c).w(metrics.switch_width).h(metrics.switch_height).clip();
    defer box.end();
    var value = on;
    return ui.toggle(c, label, &value);
}

pub const metrics = struct {
    pub const window_w: f64 = 460;
    pub const window_h: f64 = 340;
    pub const row_height: f32 = 44;
    pub const group_radius: f32 = 10;
    pub const tab_bar_radius: f32 = 9;
    pub const tab_radius: f32 = 7;
    pub const tab_height: f32 = 28;
    pub const switch_width: f32 = 40;
    pub const switch_height: f32 = 24;
    pub const recorder_min_w: f32 = 112;
    pub const recorder_height: f32 = 28;
    pub const recorder_radius: f32 = 7;
    pub const banner_radius: f32 = 8;
    pub const focus_radius: f32 = 9;
    pub const focus_border: f32 = 1.5;
};
