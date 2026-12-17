//! Window placement, Liquid Glass slab, signposts, screen geometry, and surface memory release.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const permission = @import("../permission.zig");

extern "c" fn objc_getClass(name: [*:0]const u8) ?objc.Object;

pub const Level = enum(objc.NSInteger) { floating = 3, status = 25 };

pub const GlassStyle = enum(objc.NSInteger) { regular = 0, clear = 1 };

/// Moves a window so its bottom left is at `r`'s, in Cocoa screen points.
pub fn setFrameOrigin(window: *nanoui.Window, r: permission.Rect) void {
    std.debug.assert(std.math.isFinite(r.x) and std.math.isFinite(r.y));
    objc.msg(void, window.nswindow, "setFrameOrigin:", .{objc.CGPoint{ .x = r.x, .y = r.y }});
}

pub fn setFrame(window: *nanoui.Window, r: permission.Rect) void {
    std.debug.assert(std.math.isFinite(r.x) and std.math.isFinite(r.y));
    std.debug.assert(std.math.isFinite(r.w) and std.math.isFinite(r.h) and r.w >= 0 and r.h >= 0);
    objc.msg(void, window.nswindow, "setFrame:display:animate:", .{
        objc.CGRect{ .origin = .{ .x = r.x, .y = r.y }, .size = .{ .width = r.w, .height = r.h } },
        objc.YES,
        objc.NO,
    });
}

pub fn frameOf(window: *nanoui.Window) permission.Rect {
    return toRect(objc.msg(objc.CGRect, window.nswindow, "frame", .{}));
}

/// Shows a window without making it key: the guidance panel sits beside
/// System Settings, which keeps the focus.
pub fn orderFrontRegardless(window: *nanoui.Window) void {
    objc.msg(void, window.nswindow, "orderFrontRegardless", .{});
}

const OsLog = *opaque {};
extern "c" fn _dyld_get_prog_image_header() *const anyopaque;
extern "c" fn os_log_create(subsystem: [*:0]const u8, category: [*:0]const u8) OsLog;
extern "c" fn os_signpost_enabled(log: OsLog) bool;
extern "c" fn _os_signpost_emit_with_name_impl(
    dso: *const anyopaque,
    log: OsLog,
    kind: u8,
    spid: u64,
    name: [*:0]const u8,
    format: [*:0]const u8,
    buf: [*]u8,
    size: u32,
) void;

pub const Signpost = enum {
    summon,
    keystroke,
    submit,
};

const signpost_begin: u8 = 1;
const signpost_end: u8 = 2;
const signpost_exclusive_id: u64 = 0xeeeeb0b5b2b2eeee;

var signpost_log: ?OsLog = null;
var signpost_dso: ?*const anyopaque = null;

fn signpostLog() OsLog {
    if (signpost_log) |l| return l;
    const l = os_log_create("com.nanospot.app", "PointsOfInterest");
    signpost_log = l;
    signpost_dso = _dyld_get_prog_image_header();
    return l;
}

// `logd` resolves signpost strings only from `__TEXT,__oslogstring`; `export`
// keeps ReleaseFast from merging them into `__TEXT,__const`.
export const ns_signpost_fmt: [0:0]u8 align(1) linksection("__TEXT,__oslogstring") = "".*;
export const ns_signpost_summon: [33:0]u8 align(1) linksection("__TEXT,__oslogstring") = "hot key → first presented frame".*;
const signpost_keystroke_name = "keystroke → presented frame";
export const ns_signpost_keystroke: [signpost_keystroke_name.len:0]u8 align(1) linksection("__TEXT,__oslogstring") = signpost_keystroke_name.*;
export const ns_signpost_submit: [33:0]u8 align(1) linksection("__TEXT,__oslogstring") = "Return → action handed to macOS".*;

fn signpostEmit(s: Signpost, kind: u8) void {
    const log = signpostLog();
    if (!os_signpost_enabled(log)) return;
    var buf: [2]u8 align(16) = .{ 0, 0 };
    const name: [*:0]const u8 = switch (s) {
        .summon => &ns_signpost_summon,
        .keystroke => &ns_signpost_keystroke,
        .submit => &ns_signpost_submit,
    };
    _os_signpost_emit_with_name_impl(signpost_dso.?, log, kind, signpost_exclusive_id, name, &ns_signpost_fmt, &buf, buf.len);
}

pub fn signpostBegin(s: Signpost) void {
    signpostEmit(s, signpost_begin);
}

pub fn signpostEnd(s: Signpost) void {
    signpostEmit(s, signpost_end);
}

/// For a surface's `after_frame`. nanoui 0.9.2 slows its display link to a
/// frame the view asks for later (a caret blink, a scroll bar's fade): the
/// slow link's drawables are for up to half a second ahead, and one drawn
/// at a keypress lands after the faster frames that follow, an old list
/// shown again. When that frame is due was taken before this runs.
pub fn keepLinkAtDisplayRate(c: *nanoui.ui.Context) void {
    if (c.frame_in != null) c.frame_in = 0;
}

pub fn setAlpha(window: *nanoui.Window, alpha: f64) void {
    std.debug.assert(std.math.isFinite(alpha) and alpha >= 0.0 and alpha <= 1.0);
    objc.msg(void, window.nswindow, "setAlphaValue:", .{alpha});
}

const fallback_material: objc.NSInteger = 6; // NSVisualEffectMaterialPopover

pub fn reduceTransparency() bool {
    const ws = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
    return objc.msg(objc.BOOL, ws, "accessibilityDisplayShouldReduceTransparency", .{});
}

fn useGlass() bool {
    return objc_getClass("NSGlassEffectView") != null and !reduceTransparency();
}

fn hostIsFlipped(_: objc.Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return objc.YES;
}

fn hostClass() objc.Class {
    return objc.defineClass(.{ .name = "NanospotHostView", .superclass = "NSView", .methods = &.{
        .{ .name = "isFlipped", .imp = &hostIsFlipped, .types = "c@:" },
    } });
}

fn attachSlabBacking(w: objc.Object, host: objc.Object, frame: objc.CGRect, radius: f64, style: GlassStyle, use_glass: bool) void {
    std.debug.assert(std.math.isFinite(radius) and radius >= 0);
    const local_frame: objc.CGRect = .{ .size = frame.size };
    objc.msg(void, host, "setFrame:", .{local_frame});
    objc.msg(void, host, "setAutoresizingMask:", .{@as(objc.NSUInteger, 2 | 16)});
    if (use_glass) {
        const glass = objc.msg(objc.Object, objc.alloc("NSGlassEffectView"), "initWithFrame:", .{local_frame});
        defer objc.release(glass);
        objc.msg(void, glass, "setStyle:", .{@backingInt(style)});
        objc.msg(void, glass, "setCornerRadius:", .{radius});
        objc.msg(void, w, "setContentView:", .{glass});
        objc.msg(void, glass, "setContentView:", .{host});
    } else {
        const fx = objc.msg(objc.Object, objc.alloc("NSVisualEffectView"), "initWithFrame:", .{local_frame});
        defer objc.release(fx);
        objc.msg(void, fx, "setMaterial:", .{fallback_material});
        objc.msg(void, fx, "setBlendingMode:", .{@as(objc.NSInteger, 0)}); // behindWindow
        objc.msg(void, fx, "setState:", .{@as(objc.NSInteger, 1)}); // active
        objc.msg(void, fx, "setWantsLayer:", .{objc.YES});
        if (objc.msg(?objc.Object, fx, "layer", .{})) |layer| {
            objc.msg(void, layer, "setCornerRadius:", .{radius});
            objc.msg(void, layer, "setMasksToBounds:", .{objc.YES});
        }
        objc.msg(void, w, "setContentView:", .{fx});
        objc.msg(void, fx, "addSubview:", .{host});
    }
}

/// Puts the panel's content on a clear Liquid Glass slab (NSGlassEffectView,
/// macOS 26) that refracts the desktop behind it; an appearance-adaptive
/// NSVisualEffectView where glass isn't available or transparency is reduced.
/// Returns the flipped view the surface fills: native views go in it, over
/// the surface, because nanoui's surface takes every click inside it.
pub fn installSlab(window: *nanoui.Window, radius: f64, level: Level, style: GlassStyle) ?objc.Object {
    const pool = objc.Pool.push();
    defer pool.pop();
    const w = window.nswindow;
    const surface = window.surface orelse return null;
    objc.msg(void, w, "setOpaque:", .{objc.NO});
    objc.msg(void, w, "setBackgroundColor:", .{objc.msg(objc.Object, objc.class("NSColor"), "clearColor", .{})});
    objc.msg(void, w, "setHasShadow:", .{objc.YES});
    objc.msg(void, w, "setLevel:", .{@backingInt(level)});
    objc.msg(void, w, "setAnimationBehavior:", .{@as(objc.NSInteger, 2)}); // none
    objc.msg(void, w, "setHidesOnDeactivate:", .{objc.NO});
    objc.msg(void, w, "setCollectionBehavior:", .{@as(objc.NSUInteger, (1 << 0) | (1 << 8) | (1 << 3))});
    surface.setTransparent(true);

    const content = surface.nsview;
    objc.msg(void, objc.msg(objc.Object, content, "layer", .{}), "setContentsGravity:", .{objc.nsString("bottom")});
    const host_cls = hostClass();
    if (objc.msg(?objc.Object, content, "superview", .{})) |existing_host| {
        if (objc.msg(objc.BOOL, existing_host, "isKindOfClass:", .{host_cls})) {
            _ = updateSlab(window, radius, style);
            return existing_host;
        }
    }

    objc.msg(void, content, "retain", .{});
    defer objc.msg(void, content, "release", .{});
    const frame = objc.msg(objc.CGRect, content, "frame", .{});
    const host = objc.msg(objc.Object, objc.msg(objc.Object, host_cls, "alloc", .{}), "initWithFrame:", .{frame});
    objc.msg(void, content, "setFrame:", .{objc.CGRect{ .size = frame.size }});
    objc.msg(void, content, "setAutoresizingMask:", .{@as(objc.NSUInteger, 2 | 16)});
    objc.msg(void, host, "addSubview:", .{content});
    attachSlabBacking(w, host, frame, radius, style, useGlass());
    objc.release(host);
    _ = objc.msg(objc.BOOL, w, "makeFirstResponder:", .{content});
    return host;
}

/// Swaps the window's backing slab in place when Reduce Transparency changes,
/// preserving NanospotHostView, the nanoui surface, and native child views.
/// Returns true if the backing view changed.
pub fn updateSlab(window: *nanoui.Window, radius: f64, style: GlassStyle) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    const w = window.nswindow;
    const surface = window.surface orelse return false;
    const content = surface.nsview;
    const host = objc.msg(?objc.Object, content, "superview", .{}) orelse return false;
    if (!objc.msg(objc.BOOL, host, "isKindOfClass:", .{hostClass()})) return false;
    const current_backing = objc.msg(?objc.Object, w, "contentView", .{}) orelse return false;
    const glass_cls = objc_getClass("NSGlassEffectView");
    const has_glass = if (glass_cls) |cls| objc.msg(objc.BOOL, current_backing, "isKindOfClass:", .{cls}) else false;
    const want_glass = glass_cls != null and !reduceTransparency();
    if (has_glass == want_glass) return false;

    const frame = objc.msg(objc.CGRect, current_backing, "bounds", .{});
    const first = objc.msg(?objc.Object, w, "firstResponder", .{});
    const keep_focus = first != null and first.? == content;

    objc.msg(void, host, "retain", .{});
    defer objc.msg(void, host, "release", .{});
    if (has_glass) objc.msg(void, current_backing, "setContentView:", .{@as(?objc.Object, null)});
    objc.msg(void, host, "removeFromSuperview", .{});
    attachSlabBacking(w, host, frame, radius, style, want_glass);
    if (keep_focus) _ = objc.msg(objc.BOOL, w, "makeFirstResponder:", .{content});
    return true;
}

var a11y_fn: ?*const fn (?*anyopaque) void = null;
var a11y_ctx: ?*anyopaque = null;
var a11y_observer: ?objc.Object = null;

fn onAccessibilityDisplayOptionsChanged(_: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) void {
    if (a11y_fn) |f| f(a11y_ctx);
}

/// Observes NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification on the
/// shared workspace notification center and calls `f` when display options change.
pub fn observeAccessibilityDisplayOptions(ctx: ?*anyopaque, f: *const fn (?*anyopaque) void) void {
    a11y_fn = f;
    a11y_ctx = ctx;
    if (a11y_observer != null) return;
    const pool = objc.Pool.push();
    defer pool.pop();
    const cls = objc.defineClass(.{ .name = "NanospotAccessibilityObserver", .methods = &.{
        .{ .name = "accessibilityDisplayOptionsDidChange:", .imp = &onAccessibilityDisplayOptionsChanged, .types = "v@:@" },
    } });
    const observer = objc.msg(objc.Object, cls, "new", .{});
    const ws = objc.msg(objc.Object, objc.class("NSWorkspace"), "sharedWorkspace", .{});
    const center = objc.msg(objc.Object, ws, "notificationCenter", .{});
    objc.msg(void, center, "addObserver:selector:name:object:", .{
        observer,
        objc.sel("accessibilityDisplayOptionsDidChange:"),
        objc.nsString("NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification"),
        @as(?objc.Object, null),
    });
    a11y_observer = observer;
}

pub fn systemDarkAppearance() bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    const app = objc.msg(?objc.Object, objc.class("NSApplication"), "sharedApplication", .{}) orelse return false;
    const appearance = objc.msg(?objc.Object, app, "effectiveAppearance", .{}) orelse return false;
    const name = objc.fromNSString(objc.msg(?objc.Object, appearance, "name", .{}));
    return std.mem.indexOf(u8, name, "Dark") != null;
}

fn toRect(r: objc.CGRect) permission.Rect {
    return .{ .x = r.origin.x, .y = r.origin.y, .w = r.size.width, .h = r.size.height };
}

fn screenForPointer() ?objc.Object {
    const mouse = objc.msg(objc.CGPoint, objc.class("NSEvent"), "mouseLocation", .{});
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    const n = @min(objc.msg(objc.NSUInteger, screens, "count", .{}), 32);
    var i: objc.NSUInteger = 0;
    while (i < n) : (i += 1) {
        const s = objc.msg(objc.Object, screens, "objectAtIndex:", .{i});
        const f = objc.msg(objc.CGRect, s, "frame", .{});
        const inside = mouse.x >= f.origin.x and mouse.x < f.origin.x + f.size.width and mouse.y >= f.origin.y and mouse.y < f.origin.y + f.size.height;
        if (inside) return s;
    }
    return objc.msg(?objc.Object, objc.class("NSScreen"), "mainScreen", .{});
}

fn backingScaleOf(screen: objc.Object) f32 {
    const scale: f32 = @floatCast(objc.msg(f64, screen, "backingScaleFactor", .{}));
    return if (std.math.isFinite(scale) and scale >= 1) scale else 2;
}

pub fn mainScreenVisibleFrame() permission.Rect {
    const screen = objc.msg(?objc.Object, objc.class("NSScreen"), "mainScreen", .{}) orelse
        return .{ .x = 0, .y = 0, .w = 1440, .h = 900 };
    return toRect(objc.msg(objc.CGRect, screen, "visibleFrame", .{}));
}

pub fn pointerScreenVisibleFrame() permission.Rect {
    const screen = screenForPointer() orelse return .{ .x = 0, .y = 0, .w = 1440, .h = 900 };
    return toRect(objc.msg(objc.CGRect, screen, "visibleFrame", .{}));
}

pub fn pointerScreenScale() f32 {
    const screen = screenForPointer() orelse return 2;
    return backingScaleOf(screen);
}

/// The visible frame of `NSScreen.screens[index]`, or null when that display
/// is not connected.
pub fn screenVisibleFrame(index: usize) ?permission.Rect {
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    if (index >= objc.msg(objc.NSUInteger, screens, "count", .{})) return null;
    const s = objc.msg(objc.Object, screens, "objectAtIndex:", .{@as(objc.NSUInteger, index)});
    return toRect(objc.msg(objc.CGRect, s, "visibleFrame", .{}));
}

/// The backing scale factor of `NSScreen.screens[index]`, or null when that
/// display is not connected.
pub fn screenScale(index: usize) ?f32 {
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    if (index >= objc.msg(objc.NSUInteger, screens, "count", .{})) return null;
    const s = objc.msg(objc.Object, screens, "objectAtIndex:", .{@as(objc.NSUInteger, index)});
    return backingScaleOf(s);
}

/// Orders the window in without making it key, so the user's active window
/// keeps the keyboard. nanoui's `show` makes the window key.
pub fn showWithoutFocus(window: *nanoui.Window) void {
    objc.msg(void, window.nswindow, "orderFrontRegardless", .{});
    if (window.surface) |s| s.occlusionChanged();
}

fn primaryScreenHeight() f64 {
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    if (objc.msg(objc.NSUInteger, screens, "count", .{}) == 0) return 900;
    const first = objc.msg(objc.Object, screens, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    return objc.msg(objc.CGRect, first, "frame", .{}).size.height;
}

extern "c" fn CGWindowListCopyWindowInfo(options: u32, relative_to: u32) ?objc.Object;
extern "c" fn CGRectMakeWithDictionaryRepresentation(dict: objc.Object, rect: *objc.CGRect) bool;

fn number(dict: objc.Object, key: []const u8) f64 {
    const v = objc.msg(?objc.Object, dict, "objectForKey:", .{objc.nsString(key)}) orelse return -1;
    return objc.msg(f64, v, "doubleValue", .{});
}

/// System Settings' window on screen, in Cocoa coordinates.
pub fn systemSettingsWindow() ?permission.Rect {
    const pool = objc.Pool.push();
    defer pool.pop();
    // On screen only, without desktop elements.
    const list = CGWindowListCopyWindowInfo((1 << 0) | (1 << 4), 0) orelse return null;
    defer objc.release(list);

    const n = @min(objc.msg(objc.NSUInteger, list, "count", .{}), 512);
    for (0..n) |i| {
        const info = objc.msg(objc.Object, list, "objectAtIndex:", .{i});
        if (number(info, "kCGWindowLayer") != 0 or number(info, "kCGWindowAlpha") <= 0.5) continue;
        const owner = objc.fromNSString(objc.msg(?objc.Object, info, "objectForKey:", .{objc.nsString("kCGWindowOwnerName")}));
        if (std.mem.indexOf(u8, owner, "System Settings") == null and std.mem.indexOf(u8, owner, "System Preferences") == null) continue;
        const bounds = objc.msg(?objc.Object, info, "objectForKey:", .{objc.nsString("kCGWindowBounds")}) orelse continue;
        var q: objc.CGRect = .{};
        if (!CGRectMakeWithDictionaryRepresentation(bounds, &q) or q.size.width <= 100 or q.size.height <= 100) continue;
        return permission.quartzToCocoa(toRect(q), primaryScreenHeight());
    }
    return null;
}

extern "c" fn malloc_zone_pressure_relief(zone: ?*anyopaque, goal: usize) usize;

/// Gives freed pages back to the system while the panel is hidden.
pub fn releaseFreedMemory() void {
    _ = malloc_zone_pressure_relief(null, 0);
}

/// Takes the panel off screen without `orderOut:`, which waits on
/// WindowServer for 14-16 ms at p99 on the glass panel (#195). Call
/// `finishFade` on a later run-loop turn to finish the hide.
/// Mouse events stay on: `setIgnoresMouseEvents:` waits on WindowServer for
/// 2.8-5.8 ms (#175), and the faded panel is ordered out within one turn.
pub fn fadeOutWindow(window: *nanoui.Window) void {
    if (window.surface) |s| {
        s.setPaced(false);
        s.ctx.focus = 0;
        s.last_focus = 0;
        s.is_visible = false;
    }
    setAlpha(window, 0);
}

/// Restores the alpha `fadeOutWindow` changed. With `ordered_out`, first
/// finishes the hide.
pub fn finishFade(window: *nanoui.Window, ordered_out: bool) void {
    if (ordered_out) window.hide();
    setAlpha(window, 1);
}

pub fn releaseSurface(window: *nanoui.Window) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const s = window.surface orelse return;
    if (s.is_visible) return;
    if (!s.released) {
        s.released = true;
        s.renderer.resize(.{ .w = 1, .h = 1 }, s.scale);
    }
    s.pending = true;
    s.text.images.trimDecoded();
    s.renderer.waitIdle();
    forgetImageAtlas(s);
    forgetGlyphAtlas(s);
    forgetFrameBuffers(s);
    forgetFrameStorage(s);
    forgetSessionContextStorage(&s.ctx);
    _ = s.ctx.arena.reset(.free_all);
}

const idle_glyph_atlas_size: u32 = 16;
const live_glyph_atlas_size: u32 = 2048;

fn makeGlyphTexture(device: objc.Object, side: u32) objc.Object {
    const desc = objc.msg(objc.Object, objc.class("MTLTextureDescriptor"), "texture2DDescriptorWithPixelFormat:width:height:mipmapped:", .{
        @as(objc.NSUInteger, 10), @as(objc.NSUInteger, side), @as(objc.NSUInteger, side), objc.NO,
    });
    return objc.msg(objc.Object, device, "newTextureWithDescriptor:", .{desc});
}

fn resetGlyphMaps(a: anytype) void {
    a.sprites.clearAndFree(a.gpa);
    a.symbols.clearAndFree(a.gpa);
    a.pixels.clearAndFree(a.gpa);
    a.shelf_x = 0;
    a.shelf_y = 0;
    a.shelf_h = 0;
}

fn setGlyphAtlasSize(s: *nanoui.Surface, side: u32) void {
    const a = &s.text.atlas;
    if (a.size == side) return;
    objc.release(a.texture);
    a.texture = makeGlyphTexture(a.device, side);
    a.size = side;
    resetGlyphMaps(a);
}

fn forgetGlyphAtlas(s: *nanoui.Surface) void {
    setGlyphAtlasSize(s, idle_glyph_atlas_size);
    resetGlyphMaps(&s.text.atlas);
}

fn forgetFrameBuffers(s: *nanoui.Surface) void {
    s.instances.clearAndFree(s.gpa);
    for (&s.renderer.buffers, &s.renderer.capacities) |*buffer, *capacity| {
        if (buffer.*) |b| objc.release(b);
        buffer.* = null;
        capacity.* = 0;
    }
}

pub fn forgetContextStorage(c: *nanoui.ui.Context) void {
    c.nodes.clearAndFree(c.gpa);
    c.stack.clearAndFree(c.gpa);
    c.rects.clearAndFree(c.gpa);
    c.prev_rects.clearAndFree(c.gpa);
    c.hits.clearAndFree(c.gpa);
    c.next_hits.clearAndFree(c.gpa);
    c.a11y_items.clearAndFree(c.gpa);
    c.helps.clearAndFree(c.gpa);
    c.motion.entries.clearAndFree(c.gpa);
    c.anims.clearAndFree(c.gpa);
    c.truncates.clearAndFree(c.gpa);
    c.selection.deinit(c.gpa);
    c.selection = .{};
}

fn forgetSessionContextStorage(c: *nanoui.ui.Context) void {
    c.edits.clearAndFree(c.gpa);
    c.scroll.clearAndFree(c.gpa);
    c.scroll_x.clearAndFree(c.gpa);
    c.overscroll.clearAndFree(c.gpa);
    c.scrollbars.clearAndFree(c.gpa);
    c.scroll_max.clearAndFree(c.gpa);
    c.scroll_follow.clearAndFree(c.gpa);
    c.scroll_seen.clearAndFree(c.gpa);
    c.overlay_bars.clearAndFree(c.gpa);
    c.scroll_cap.clearAndFree(c.gpa);
    c.scroll_moved.clearAndFree(c.gpa);
    c.motion_store.map.clearAndFree(c.gpa);
    c.memory.clearAndFree(c.gpa);
    c.textures.clearAndFree(c.gpa);
    c.layers.clearAndFree(c.gpa);
    c.hot_path.clearAndFree(c.gpa);
    c.focusable_ids.clearAndFree(c.gpa);
    c.last_focusable_ids.clearAndFree(c.gpa);
    c.drop_targets.clearAndFree(c.gpa);
}

fn freeTextLayouts(gpa: std.mem.Allocator, map: anytype) void {
    var it = map.valueIterator();
    while (it.next()) |l| gpa.free(l.glyphs);
    map.clearAndFree(gpa);
}

fn forgetFrameStorage(s: *nanoui.Surface) void {
    forgetContextStorage(&s.ctx);
    s.pasted.clearAndFree(s.gpa);
    freeTextLayouts(s.text.gpa, &s.text.layouts);
    freeTextLayouts(s.text.gpa, &s.text.previous);
    s.text.wraps.deinit(s.text.gpa);
    s.text.wraps = .{};
    s.text.scratch_glyphs.clearAndFree(s.text.gpa);
    s.text.scratch_points.clearAndFree(s.text.gpa);
    s.text.scratch_bytes_of.clearAndFree(s.text.gpa);
    s.text.scratch_indices.clearAndFree(s.text.gpa);
}

fn forgetImageAtlas(s: *nanoui.Surface) void {
    s.renderer.releaseImages();
    std.debug.assert(s.renderer.images_texture == null and s.renderer.images_side == 0);
    const im = &s.text.images;
    if (im.pixels.len > 0) {
        im.gpa.free(im.pixels);
        im.pixels = &.{};
    }
    im.headers.clearAndFree(im.gpa);
    im.decoded.clearAndFree(im.gpa);
    im.entries.clearAndFree(im.gpa);
    im.svgs.clearAndFree(im.gpa);
    im.shelf_x = 0;
    im.shelf_y = 0;
    im.shelf_h = 0;
    im.resets +%= 1;
}

pub fn restoreGlyphAtlas(window: *nanoui.Window) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const s = window.surface orelse return;
    if (s.text.atlas.size < live_glyph_atlas_size) setGlyphAtlasSize(s, live_glyph_atlas_size);
}

pub fn drawBeforeOcclusionUpdate(window: *nanoui.Window) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const s = window.surface orelse return;
    if (s.released) {
        s.released = false;
        s.renderer.resize(s.size, s.scale);
    }
    if (s.text.atlas.size < live_glyph_atlas_size) setGlyphAtlasSize(s, live_glyph_atlas_size);
    s.is_visible = true;
}
