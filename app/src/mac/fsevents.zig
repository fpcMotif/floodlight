//! An FSEvents stream on one folder, delivered on a private serial queue.
//! The queue is the File Index updater: every callback and every job `run`
//! queues executes there, one at a time.

const std = @import("std");
const assert = std.debug.assert;

/// Called on the stream's queue with each batch of changed absolute paths.
/// `rescan` is set when FSEvents dropped events and only a full scan can
/// tell what changed.
pub const Handler = struct {
    ctx: ?*anyopaque,
    changed: *const fn (ctx: ?*anyopaque, paths: []const []const u8, rescan: bool) void,
};

pub const Stream = struct {
    gpa: std.mem.Allocator = undefined,
    ref: ?*anyopaque = null,
    queue: ?*anyopaque = null,
    handler: Handler = undefined,
    /// Queue only. Reused across batches, so steady churn stops allocating.
    paths: std.ArrayList([]const u8) = .empty,
    active: std.atomic.Value(bool) = .init(false),

    /// `s` must not move until `stop` returns.
    pub fn start(s: *Stream, gpa: std.mem.Allocator, root: []const u8, latency_s: f64, handler: Handler) !void {
        assert(s.ref == null);
        assert(root.len > 0);
        s.gpa = gpa;
        s.handler = handler;
        const queue = dispatch_queue_create("com.nanospot.file-index", null) orelse return error.NoQueue;
        errdefer dispatch_release(queue);

        const path = CFStringCreateWithBytes(null, root.ptr, @intCast(root.len), cf_string_encoding_utf8, 0) orelse
            return error.NoPathString;
        defer CFRelease(path);

        const values = [_]?*const anyopaque{path};
        const array = CFArrayCreate(null, &values, values.len, &kCFTypeArrayCallBacks) orelse
            return error.NoPathArray;
        defer CFRelease(array);

        const context: Context = .{ .info = s };
        const ref = FSEventStreamCreate(null, callback, &context, array, event_id_since_now, latency_s, create_flags) orelse
            return error.NoEventStream;
        FSEventStreamSetDispatchQueue(ref, queue);
        if (FSEventStreamStart(ref) == 0) {
            FSEventStreamInvalidate(ref);
            FSEventStreamRelease(ref);
            return error.EventStreamNotStarted;
        }
        s.ref = ref;
        s.queue = queue;
        s.active.store(true, .release);
        assert(s.ref != null and s.queue != null);
    }

    /// Stops the stream and waits for the queue to drain, so no callback or
    /// queued job outlives the call.
    pub fn stop(s: *Stream) void {
        const ref = s.ref orelse return;
        const queue = s.queue.?;
        s.active.store(false, .release);
        FSEventStreamStop(ref);
        FSEventStreamInvalidate(ref);
        FSEventStreamRelease(ref);
        dispatch_sync_f(queue, null, drained);
        dispatch_release(queue);
        s.paths.deinit(s.gpa);
        s.* = .{};
    }

    /// Queues `job` behind any batch in flight. Any thread; a no-op once
    /// stopped or before `start`.
    pub fn run(s: *Stream, ctx: ?*anyopaque, job: *const fn (?*anyopaque) callconv(.c) void) void {
        if (!s.active.load(.acquire)) return;
        dispatch_async_f(s.queue.?, ctx, job);
    }

    fn drained(_: ?*anyopaque) callconv(.c) void {}

    fn callback(
        _: ?*anyopaque,
        info: ?*anyopaque,
        n: usize,
        raw_paths: ?*anyopaque,
        flags: [*]const u32,
        _: [*]const u64,
    ) callconv(.c) void {
        const s: *Stream = @ptrCast(@alignCast(info));
        const paths: [*]const [*:0]const u8 = @ptrCast(@alignCast(raw_paths));
        s.paths.clearRetainingCapacity();
        var rescan = false;
        for (0..n) |i| {
            if (flags[i] & rescan_flags != 0) rescan = true;
            s.paths.append(s.gpa, std.mem.span(paths[i])) catch {
                rescan = true;
                break;
            };
        }
        assert(s.paths.items.len <= n);
        s.handler.changed(s.handler.ctx, s.paths.items, rescan);
    }
};

const Callback = *const fn (?*anyopaque, ?*anyopaque, usize, ?*anyopaque, [*]const u32, [*]const u64) callconv(.c) void;

const Context = extern struct {
    version: isize = 0,
    info: ?*anyopaque,
    retain: ?*const anyopaque = null,
    release: ?*const anyopaque = null,
    copy_description: ?*const anyopaque = null,
};

// <CoreServices/FSEvents.h>
const event_id_since_now: u64 = 0xFFFF_FFFF_FFFF_FFFF;
const flag_no_defer: u32 = 0x02;
const flag_file_events: u32 = 0x10;
const create_flags = flag_no_defer | flag_file_events;
const flag_must_scan_sub_dirs: u32 = 0x01;
const flag_user_dropped: u32 = 0x02;
const flag_kernel_dropped: u32 = 0x04;
const flag_root_changed: u32 = 0x20;
const rescan_flags = flag_must_scan_sub_dirs | flag_user_dropped | flag_kernel_dropped | flag_root_changed;
const cf_string_encoding_utf8: u32 = 0x0800_0100;

/// `CFArrayCallBacks`: a version and four function pointers.
const ArrayCallBacks = extern struct { words: [5]usize };
extern "c" const kCFTypeArrayCallBacks: ArrayCallBacks;

extern "c" fn FSEventStreamCreate(allocator: ?*anyopaque, cb: Callback, context: *const Context, paths: *anyopaque, since: u64, latency: f64, flags: u32) ?*anyopaque;
extern "c" fn FSEventStreamSetDispatchQueue(stream: *anyopaque, queue: ?*anyopaque) void;
extern "c" fn FSEventStreamStart(stream: *anyopaque) u8;
extern "c" fn FSEventStreamStop(stream: *anyopaque) void;
extern "c" fn FSEventStreamInvalidate(stream: *anyopaque) void;
extern "c" fn FSEventStreamRelease(stream: *anyopaque) void;
extern "c" fn CFStringCreateWithBytes(alloc: ?*anyopaque, bytes: [*]const u8, len: isize, encoding: u32, external: u8) ?*anyopaque;
extern "c" fn CFArrayCreate(alloc: ?*anyopaque, values: [*]const ?*const anyopaque, n: isize, callbacks: *const ArrayCallBacks) ?*anyopaque;
extern "c" fn CFRelease(obj: *anyopaque) void;
extern "c" fn dispatch_queue_create(label: [*:0]const u8, attr: ?*anyopaque) ?*anyopaque;
extern "c" fn dispatch_async_f(queue: *anyopaque, context: ?*anyopaque, work: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_sync_f(queue: *anyopaque, context: ?*anyopaque, work: *const fn (?*anyopaque) callconv(.c) void) void;
extern "c" fn dispatch_release(obj: *anyopaque) void;
