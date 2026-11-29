const std = @import("std");
const assert = std.debug.assert;

const CFTypeRef = *const anyopaque;
const CFIndex = isize;
const utf8_encoding: u32 = 0x08000100;
const event_id_since_now: u64 = 0xFFFFFFFFFFFFFFFF;

pub const flag_must_scan_sub_dirs: u32 = 0x00000001;

const StreamContext = extern struct {
    version: CFIndex = 0,
    info: ?*anyopaque,
    retain: ?*const anyopaque = null,
    release: ?*const anyopaque = null,
    copy_description: ?*const anyopaque = null,
};

const StreamCallback = *const fn (stream: ?*anyopaque, info: ?*anyopaque, count: usize, paths: [*]const [*:0]const u8, flags: [*]const u32, ids: [*]const u64) callconv(.c) void;

extern "c" fn CFStringCreateWithBytes(allocator: ?CFTypeRef, bytes: [*]const u8, len: CFIndex, encoding: u32, external: u8) ?CFTypeRef;
extern "c" fn CFArrayCreate(allocator: ?CFTypeRef, values: [*]const ?CFTypeRef, count: CFIndex, callbacks: ?*const anyopaque) ?CFTypeRef;
extern "c" fn CFRelease(cf: CFTypeRef) void;
extern "c" const kCFTypeArrayCallBacks: anyopaque;
extern "c" fn FSEventStreamCreate(allocator: ?CFTypeRef, callback: StreamCallback, context: *const StreamContext, paths: CFTypeRef, since: u64, latency: f64, flags: u32) ?*anyopaque;
extern "c" fn FSEventStreamSetDispatchQueue(stream: *anyopaque, queue: ?*anyopaque) void;
extern "c" fn FSEventStreamStart(stream: *anyopaque) u8;
extern "c" fn FSEventStreamStop(stream: *anyopaque) void;
extern "c" fn FSEventStreamInvalidate(stream: *anyopaque) void;
extern "c" fn FSEventStreamRelease(stream: *anyopaque) void;
extern "c" fn dispatch_queue_create(label: [*:0]const u8, attr: ?*anyopaque) ?*anyopaque;
extern "c" fn dispatch_sync_f(queue: *anyopaque, context: ?*anyopaque, work: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_release(object: *anyopaque) void;

pub const max_folders = 8;

pub const OnEvent = *const fn (ctx: ?*anyopaque, path: []const u8, flags: u32) void;

pub const FolderWatch = struct {
    ctx: ?*anyopaque = null,
    on_event: OnEvent = noEvent,
    stream: ?*anyopaque = null,
    queue: ?*anyopaque = null,

    pub fn start(w: *FolderWatch, folders: []const []const u8, latency_s: f64, ctx: ?*anyopaque, on_event: OnEvent) !void {
        assert(w.stream == null);
        assert(folders.len > 0 and folders.len <= max_folders);
        w.ctx = ctx;
        w.on_event = on_event;
        var cf_paths: [max_folders]?CFTypeRef = undefined;
        var made: usize = 0;
        defer for (cf_paths[0..made]) |p| CFRelease(p.?);
        for (folders) |f| {
            cf_paths[made] = CFStringCreateWithBytes(null, f.ptr, @intCast(f.len), utf8_encoding, 0) orelse return error.FolderWatch;
            made += 1;
        }
        const array = CFArrayCreate(null, &cf_paths, @intCast(made), &kCFTypeArrayCallBacks) orelse return error.FolderWatch;
        defer CFRelease(array);
        const context: StreamContext = .{ .info = w };
        const stream = FSEventStreamCreate(null, callback, &context, array, event_id_since_now, latency_s, 0) orelse return error.FolderWatch;
        const queue = dispatch_queue_create("nanospot.folder-watch", null) orelse {
            FSEventStreamRelease(stream);
            return error.FolderWatch;
        };
        FSEventStreamSetDispatchQueue(stream, queue);
        if (FSEventStreamStart(stream) == 0) {
            FSEventStreamInvalidate(stream);
            FSEventStreamRelease(stream);
            dispatch_release(queue);
            return error.FolderWatch;
        }
        w.stream = stream;
        w.queue = queue;
        assert(w.stream != null and w.queue != null);
    }

    pub fn stop(w: *FolderWatch) void {
        const stream = w.stream orelse return;
        const queue = w.queue.?;
        FSEventStreamStop(stream);
        FSEventStreamInvalidate(stream);
        dispatch_sync_f(queue, null, drained);
        FSEventStreamRelease(stream);
        dispatch_release(queue);
        w.stream = null;
        w.queue = null;
    }

    fn callback(_: ?*anyopaque, info: ?*anyopaque, count: usize, paths: [*]const [*:0]const u8, flags: [*]const u32, _: [*]const u64) callconv(.c) void {
        const w: *FolderWatch = @ptrCast(@alignCast(info orelse return));
        assert(w.stream != null);
        assert(count < std.math.maxInt(u32));
        for (0..count) |i| w.on_event(w.ctx, std.mem.span(paths[i]), flags[i]);
    }
};

fn noEvent(_: ?*anyopaque, _: []const u8, _: u32) void {}

fn drained(_: ?*anyopaque) callconv(.c) void {}
