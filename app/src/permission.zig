//! The Full Disk Access grant flow: open System Settings at the list, float
//! a guidance panel under its window with the app to drag in, and watch for
//! the grant.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const chrome = @import("chrome.zig");
const space = chrome.space;
const type_size = chrome.type_size;

pub const Phase = enum { idle, guiding, granted, dismissed };

/// How long the granted state stays on screen before the panel goes.
pub const granted_linger_ms: u32 = 1500;
pub const poll_ms: u32 = 500;
pub const slow_poll_ms: u32 = 5000;
pub const fast_polls: u32 = 120;

/// A rectangle in Cocoa screen points: origin at the bottom left.
pub const Rect = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,

    pub fn midX(r: Rect) f64 {
        return r.x + r.w / 2;
    }
};

pub const Screen = struct {
    frame: Rect,
    visible: Rect,
};

pub const panel_w: f64 = 380;
pub const panel_h: f64 = 128;
pub const anchor_gap: f64 = 12;
const screen_margin_x: f64 = 12;
const screen_margin_y: f64 = 8;

/// The visible frame of the display containing `rect` (largest overlap, or
/// center match), or null if no display overlaps `rect`.
pub fn screenContaining(rect: Rect, screens: []const Screen) ?Rect {
    var best: ?Rect = null;
    var best_area: f64 = 0;
    const cx = rect.x + rect.w / 2;
    const cy = rect.y + rect.h / 2;
    for (screens) |s| {
        const x0 = @max(rect.x, s.frame.x);
        const y0 = @max(rect.y, s.frame.y);
        const x1 = @min(rect.x + rect.w, s.frame.x + s.frame.w);
        const y1 = @min(rect.y + rect.h, s.frame.y + s.frame.h);
        const area = @max(0.0, x1 - x0) * @max(0.0, y1 - y0);
        if (area > best_area) {
            best_area = area;
            best = s.visible;
        } else if (best == null and cx >= s.frame.x and cx < s.frame.x + s.frame.w and cy >= s.frame.y and cy < s.frame.y + s.frame.h) {
            best = s.visible;
        }
    }
    return best;
}

fn anchorY(ref: Rect, screen: Rect) f64 {
    const min_y = screen.y + screen_margin_y;
    const max_y = @max(min_y, screen.y + screen.h - panel_h - screen_margin_y);
    const below = ref.y - panel_h - anchor_gap;
    if (below >= min_y) return std.math.clamp(below, min_y, max_y);
    const above = ref.y + ref.h + anchor_gap;
    if (above <= max_y) return @max(min_y, above);
    const space_below = ref.y - screen.y;
    const space_above = (screen.y + screen.h) - (ref.y + ref.h);
    return std.math.clamp(if (space_above >= space_below) above else below, min_y, max_y);
}

/// Below System Settings' window with a positive gap (flipping above when
/// bottom room is insufficient), else anchored to the parent panel, else low
/// on the screen; always clamped inside `screen`.
pub fn anchorFrame(target: ?Rect, parent: ?Rect, screen: Rect) Rect {
    const min_x = screen.x + screen_margin_x;
    const max_x = @max(min_x, screen.x + screen.w - panel_w - screen_margin_x);
    const min_y = screen.y + screen_margin_y;
    const max_y = @max(min_y, screen.y + screen.h - panel_h - screen_margin_y);
    if (target orelse parent) |ref| {
        return .{
            .x = std.math.clamp(ref.midX() - panel_w / 2, min_x, max_x),
            .y = anchorY(ref, screen),
            .w = panel_w,
            .h = panel_h,
        };
    }
    return .{
        .x = std.math.clamp(screen.midX() - panel_w / 2, min_x, max_x),
        .y = std.math.clamp(screen.y + 80, min_y, max_y),
        .w = panel_w,
        .h = panel_h,
    };
}

/// CGWindowList bounds (origin top left of the primary screen) to Cocoa's.
pub fn quartzToCocoa(q: Rect, primary_screen_h: f64) Rect {
    return .{ .x = q.x, .y = primary_screen_h - (q.y + q.h), .w = q.w, .h = q.h };
}

/// Moves only past a few points, so polling doesn't jitter the panel.
pub fn shouldMove(from: Rect, to: Rect) bool {
    return @abs(to.x - from.x) > 4 or @abs(to.y - from.y) > 4;
}

/// Reference frames used to anchor the guidance panel while `.guiding`.
pub const Anchors = struct {
    settings: ?Rect = null,
    parent: ?Rect = null,
    screen: Rect = .{ .x = 0, .y = 0, .w = 1440, .h = 900 },
};

pub const WindowOp = union(enum) {
    keep,
    show: Rect,
    move: Rect,
    redraw,
    hide,
};

pub const DragOp = union(enum) {
    keep,
    clear,
    place: [4]f64,

    pub fn rect(op: DragOp) ??[4]f64 {
        return switch (op) {
            .keep => null,
            .clear => @as(?[4]f64, null),
            .place => |r| r,
        };
    }
};

pub const Outcome = struct {
    open_settings: bool = false,
    window: WindowOp = .keep,
    drag: DragOp = .keep,
    poll_ms: ?u32 = null,
    linger_ms: ?u32 = null,
    rebuild_index: bool = false,
    open_search: bool = false,
};

pub fn noOp(_: ?*anyopaque) void {}

/// Windowless controller and view for the Full Disk Access grant flow.
pub const Grant = struct {
    phase: Phase = .idle,
    app_name: []const u8 = "Nanospot",
    /// The app's icon as PNG, when the shell has one.
    icon_png: ?[]const u8 = null,
    anchors: Anchors = .{},
    read_anchors: ?*const fn (?*anyopaque) Anchors = null,
    on_request: *const fn (?*anyopaque) void = noOp,
    ctx: ?*anyopaque = null,
    /// Where the app card was laid out last frame; the window puts its native drag source there.
    card: ?ui.Rect = null,
    card_hovered: bool = false,
    card_pressed: bool = false,

    polls: u32 = 0,
    visible: bool = false,
    placed_frame: ?Rect = null,
    placed_card: ?ui.Rect = null,
    poll_armed: bool = false,
    lingering: bool = false,
    close_requested: bool = false,

    pub fn view(g: *Grant) ui.View {
        return .init(g, draw);
    }

    pub fn setCardPointer(g: *Grant, hovered: bool, pressed: bool) bool {
        if (g.card_hovered == hovered and g.card_pressed == pressed) return false;
        g.card_hovered = hovered;
        g.card_pressed = pressed;
        return true;
    }

    pub fn isGuiding(g: *const Grant) bool {
        return g.phase == .guiding;
    }

    pub fn pollDelayMs(g: *const Grant) u32 {
        return if (g.phase == .dismissed or g.polls >= fast_polls) slow_poll_ms else poll_ms;
    }

    fn currentAnchor(g: *const Grant) Rect {
        const a = if (g.read_anchors) |r| r(g.ctx) else g.anchors;
        return anchorFrame(a.settings, a.parent, a.screen);
    }

    fn enterGranted(g: *Grant) Outcome {
        g.phase = .granted;
        g.close_requested = false;
        g.card = null;
        g.placed_card = null;
        g.card_hovered = false;
        g.card_pressed = false;
        var out: Outcome = .{ .rebuild_index = true };
        if (g.visible) {
            out.window = .redraw;
            out.drag = .clear;
            if (!g.lingering) {
                g.lingering = true;
                out.linger_ms = granted_linger_ms;
            }
        }
        return out;
    }

    fn hidePanel(g: *Grant) Outcome {
        g.visible = false;
        g.placed_frame = null;
        g.card = null;
        g.placed_card = null;
        g.card_hovered = false;
        g.card_pressed = false;
        return .{ .window = .hide, .drag = .clear };
    }

    pub fn begin(g: *Grant, granted: bool) Outcome {
        if (g.phase == .granted) return .{};
        if (granted) return g.enterGranted();
        g.close_requested = false;
        var out: Outcome = .{};
        if (g.phase != .guiding) {
            g.polls = 0;
            g.phase = .guiding;
            out.open_settings = true;
        }
        const want = g.currentAnchor();
        g.visible = true;
        g.placed_frame = want;
        out.window = .{ .show = want };
        if (!g.poll_armed) {
            g.poll_armed = true;
            out.poll_ms = g.pollDelayMs();
        }
        return out;
    }

    pub fn poll(g: *Grant, granted: bool) Outcome {
        g.poll_armed = false;
        if (g.close_requested) {
            var out = g.dismiss();
            if (granted and g.phase == .dismissed) {
                g.phase = .granted;
                g.poll_armed = false;
                out.poll_ms = null;
                out.rebuild_index = true;
            }
            return out;
        }
        switch (g.phase) {
            .idle, .granted => return .{},
            .dismissed => {
                if (granted) {
                    g.phase = .granted;
                    return .{ .rebuild_index = true };
                }
                g.poll_armed = true;
                return .{ .poll_ms = slow_poll_ms };
            },
            .guiding => {},
        }
        g.polls +|= 1;
        if (granted) return g.enterGranted();
        const want = g.currentAnchor();
        var out: Outcome = .{};
        if (!g.visible) {
            g.visible = true;
            g.placed_frame = want;
            out.window = .{ .show = want };
        } else if (g.placed_frame == null or shouldMove(g.placed_frame.?, want)) {
            g.placed_frame = want;
            out.window = .{ .move = want };
        }
        g.poll_armed = true;
        out.poll_ms = g.pollDelayMs();
        return out;
    }

    pub fn dismiss(g: *Grant) Outcome {
        g.close_requested = false;
        switch (g.phase) {
            .guiding => {
                g.phase = .dismissed;
                var out = g.hidePanel();
                if (!g.poll_armed) {
                    g.poll_armed = true;
                    out.poll_ms = slow_poll_ms;
                }
                return out;
            },
            .granted => return if (g.visible) g.hidePanel() else .{},
            .idle, .dismissed => return .{},
        }
    }

    pub fn lingerTimedOut(g: *Grant) Outcome {
        g.lingering = false;
        if (g.phase == .granted and g.visible) {
            var out = g.hidePanel();
            out.open_search = true;
            return out;
        }
        return .{};
    }

    pub fn applyPending(g: *Grant) Outcome {
        if (g.close_requested) return g.dismiss();
        if (g.phase != .guiding) {
            if (g.placed_card != null) {
                g.placed_card = null;
                return .{ .drag = .clear };
            }
            return .{};
        }
        if (std.meta.eql(g.placed_card, g.card)) return .{};
        g.placed_card = g.card;
        if (g.card) |r| return .{ .drag = .{ .place = .{ r.x, r.y, r.w, r.h } } };
        return .{ .drag = .clear };
    }

    fn draw(g: *Grant, c: *ui.Context) void {
        const th = c.theme;
        const before = g.card;
        const was_close = g.close_requested;
        defer if (!std.meta.eql(before, g.card) or g.close_requested != was_close) g.on_request(g.ctx);
        const S = ui.Shortcut;
        if ((g.phase == .guiding or g.phase == .granted) and (c.shortcut(.{ .key = S.escape }) or c.shortcut(.{ .key = 'w', .cmd = true }))) {
            g.close_requested = true;
        }
        if (g.phase != .guiding) g.card = null;
        // The window's glass slab is the material; this only draws its rim.
        const root = ui.div(c).column().sizeFull().px(space.edge).py(space.gap).gap(space.pad).rounded(metrics.radius).border(chrome.outline(th));
        defer root.end();
        // Seen once per install, so it may move: the grant eases in. A phase
        // that flips back mid-way turns the same value around.
        const settled = ui.tween(c, root.id(), 0, if (g.phase == .granted) 1 else 0, metrics.settle_seconds, .ease_out);
        switch (g.phase) {
            .guiding => g.guidingView(c),
            .granted => grantedView(c, settled),
            .idle, .dismissed => {},
        }
    }

    fn guidingView(g: *Grant, c: *ui.Context) void {
        const th = c.theme;
        const tone = chrome.tone(th);
        const blue = chrome.hue(th, .blue);
        {
            const head = ui.div(c).row().wFull().gap(space.snug).itemsCenter();
            defer head.end();
            ui.icon(c, "arrow.up", .{ .size = type_size.chip, .weight = .semibold, .color = blue });
            ui.text(c, c.print("Drag {s} into the Full Disk Access list", .{g.app_name}), .{ .size = type_size.body, .weight = .medium, .truncate = .ellipsis });
            ui.spacer(c);
            const close = ui.div(c).w(metrics.close_hit_size).h(metrics.close_hit_size).center().roundedFull().control();
            const it = c.interact(close.index, .{});
            c.addA11y(close.index, .button, "Close", "", false, true);
            _ = close.bg(th.muted.alpha(chrome.pointerAlpha(0, it)));
            ui.icon(c, "xmark", .{ .size = type_size.micro, .weight = .bold, .color = tone.secondary });
            if (it.clicked) {
                c.changed = true;
                g.close_requested = true;
            }
            close.end();
        }
        {
            const card = ui.div(c).row().wFull().h(metrics.card_height).px(space.gap).gap(space.pad).itemsCenter().rounded(metrics.card_radius).control();
            defer card.end();
            const card_it = card.interaction();
            const hovered = g.card_hovered or card_it.hovered;
            const pressed = g.card_pressed or card_it.pressed;
            const card_alpha = chrome.fill.card + if (pressed) chrome.press_alpha_step else if (hovered) chrome.hover_alpha_step else 0;
            _ = card.bg(th.muted.alpha(card_alpha));
            if (hovered or pressed) _ = card.border(chrome.outline(th)).borderW(chrome.metrics.hairline);
            g.card = card_it.rect;
            if (g.icon_png) |png| {
                _ = ui.image(c, .{ .key = "app-icon", .bytes = png, .max_width = metrics.app_icon_size, .max_height = metrics.app_icon_size, .radius = space.snug });
            } else ui.icon(c, "app.fill", .{ .size = metrics.app_symbol_size, .color = blue });
            ui.text(c, g.app_name, .{ .size = type_size.inspector_row, .weight = .medium });
            ui.spacer(c);
            ui.icon(c, "line.3.horizontal", .{ .size = type_size.key_chip, .color = tone.tertiary });
        }
        ui.text(c, c.print("Or click + in System Settings and choose {s}", .{g.app_name}), .{ .size = type_size.key_chip, .color = tone.secondary });
    }

    fn grantedView(c: *ui.Context, settled: f32) void {
        const th = c.theme;
        const row = ui.div(c).row().sizeFull().px(space.pad).gap(space.gap).itemsCenter().opacity(settled);
        defer row.end();
        {
            const mark = ui.div(c).scale(metrics.settle_from_scale + (1 - metrics.settle_from_scale) * settled);
            defer mark.end();
            ui.icon(c, "checkmark.circle.fill", .{ .size = metrics.check_size, .color = chrome.hue(th, .green) });
        }
        const col = ui.div(c).column().gap(space.tight);
        defer col.end();
        ui.text(c, "Full Disk Access Granted", .{ .size = type_size.empty_state, .weight = .semibold });
        ui.text(c, "You\u{2019}re ready to search everywhere.", .{ .size = type_size.chip, .color = chrome.tone(th).secondary });
    }
};

/// The guidance panel's own sizes; the rest are `chrome`'s.
pub const metrics = struct {
    pub const radius: f32 = 16;
    pub const card_height: f32 = 34;
    /// Inside a 16 point panel 12 from its edge, 4 would be concentric; 8
    /// reads as the row it is.
    pub const card_radius: f32 = 8;
    pub const close_hit_size: f32 = 24;
    pub const app_icon_size: f32 = 22;
    pub const app_symbol_size: f32 = 18;
    pub const check_size: f32 = 24;
    /// Short enough to finish before the eye lands, long enough to read as arriving.
    pub const settle_seconds: f32 = 0.18;
    pub const settle_from_scale: f32 = 0.95;
};
