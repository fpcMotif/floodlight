//! Bounded background metadata cache for file and folder rows.
//! Moves `std.c.stat` off the UI thread with fixed LRU eviction and a Wake
//! callback matching `icons.Cache`.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const max_entries: usize = 512;
const max_pending: usize = 256;
const max_batch: usize = 16;

extern "c" fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;
const qos_class_user_initiated: c_uint = 0x19;

pub const Meta = struct {
    size: ?u64 = null,
    modified: ?i64 = null,
};

pub const Wake = struct {
    ctx: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,
};

pub const StatFn = *const fn (ctx: ?*anyopaque, path: []const u8, is_file: bool) Meta;

fn noWake(_: ?*anyopaque) void {}

pub fn defaultStat(_: ?*anyopaque, path: []const u8, is_file: bool) Meta {
    if (path.len == 0 or path.len >= std.posix.PATH_MAX) return .{};
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [:0]const u8 = buf[0..path.len :0];
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, z, 0, .{ .SIZE = true, .MTIME = true }, &stx);
        if (std.os.linux.errno(rc) != .SUCCESS) return .{};
        return .{
            .size = if (is_file) stx.size else null,
            .modified = stx.mtime.sec,
        };
    }
    var st: std.c.Stat = undefined;
    if (std.c.stat(z, &st) != 0) return .{};
    return .{
        .size = if (is_file) std.math.cast(u64, st.size) else null,
        .modified = st.mtime().sec,
    };
}

pub const Cache = struct {
    const Entry = struct {
        meta: Meta,
        access_seq: u64,
    };

    const Job = struct {
        seq: u64,
        path: []u8,
        is_file: bool,
    };

    const Result = struct {
        seq: u64,
        path: []u8,
        meta: Meta,
    };

    gpa: std.mem.Allocator,
    capacity: usize = max_entries,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    queued: std.StringHashMapUnmanaged(void) = .empty,
    access_seq: u64 = 1,
    session_seq: u64 = 1,
    worker_started: bool = false,

    io: std.Io = undefined,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    stopped: bool = false,
    active_seq: u64 = 1,
    pending_jobs: std.ArrayList(Job) = .empty,
    pending_head: usize = 0,
    ready: std.ArrayList(Result) = .empty,
    wake_scheduled: bool = false,
    stat_ctx: ?*anyopaque = null,
    stat_fn: StatFn = defaultStat,
    wake: Wake = .{},

    pub fn init(gpa: std.mem.Allocator) Cache {
        var c: Cache = undefined;
        c.initInPlace(gpa);
        return c;
    }

    pub fn initInPlace(c: *Cache, gpa: std.mem.Allocator) void {
        c.* = .{ .gpa = gpa };
    }

    pub fn deinit(c: *Cache) void {
        c.stopWorker();
        c.freeAllQueued();
        c.pending_jobs.deinit(c.gpa);
        c.ready.deinit(c.gpa);
        c.freeEntries();
        c.entries.deinit(c.gpa);
        c.freeQueuedKeys();
        c.queued.deinit(c.gpa);
        c.* = undefined;
    }

    pub fn startWorker(c: *Cache, io: std.Io, wake: Wake) void {
        c.startWorkerWith(io, null, defaultStat, wake);
    }

    pub fn startWorkerWith(c: *Cache, io: std.Io, stat_ctx: ?*anyopaque, stat_fn: StatFn, wake: Wake) void {
        if (c.worker_started) return;
        assert(c.capacity > 0);
        c.io = io;
        c.stat_ctx = stat_ctx;
        c.stat_fn = stat_fn;
        c.wake = wake;
        c.stopped = false;
        c.active_seq = c.session_seq;
        c.thread = std.Thread.spawn(.{}, run, .{c}) catch |err| {
            if (!builtin.is_test) std.log.err("row_meta: no worker thread: {s}", .{@errorName(err)});
            return;
        };
        c.worker_started = true;
    }

    pub fn stopWorker(c: *Cache) void {
        const th = c.thread orelse return;
        c.mutex.lockUncancelable(c.io);
        c.stopped = true;
        c.cond.signal(c.io);
        c.mutex.unlock(c.io);
        th.join();
        c.thread = null;
        c.worker_started = false;
    }

    pub fn count(c: *const Cache) usize {
        return c.entries.count();
    }

    pub fn lookupOrEnqueue(c: *Cache, path: []const u8, is_file: bool) ?Meta {
        if (path.len == 0) return null;
        if (c.entries.getPtr(path)) |entry| {
            entry.access_seq = c.access_seq;
            c.access_seq += 1;
            return entry.meta;
        }
        if (!c.worker_started) return null;
        if (c.queued.contains(path)) return null;
        if (c.queued.count() >= max_pending) return null;

        const queued_key = c.gpa.dupe(u8, path) catch return null;
        const job_path = c.gpa.dupe(u8, path) catch {
            c.gpa.free(queued_key);
            return null;
        };
        c.queued.put(c.gpa, queued_key, {}) catch {
            c.gpa.free(job_path);
            c.gpa.free(queued_key);
            return null;
        };
        {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            c.pending_jobs.append(c.gpa, .{
                .seq = c.session_seq,
                .path = job_path,
                .is_file = is_file,
            }) catch {
                if (c.queued.fetchRemove(path)) |old| c.gpa.free(old.key);
                c.gpa.free(job_path);
                return null;
            };
            c.cond.signal(c.io);
        }
        return null;
    }

    pub fn poll(c: *Cache) bool {
        if (!c.worker_started) return false;
        var batch: std.ArrayList(Result) = .empty;
        {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            batch = c.ready;
            c.ready = .empty;
            c.wake_scheduled = false;
        }
        defer batch.deinit(c.gpa);

        var changed = false;
        for (batch.items) |res| {
            if (res.seq != c.session_seq) {
                c.gpa.free(res.path);
                continue;
            }
            if (c.queued.fetchRemove(res.path)) |old| c.gpa.free(old.key);
            if (c.insert(res.path, res.meta)) {
                changed = true;
            } else {
                c.gpa.free(res.path);
            }
        }
        return changed;
    }

    pub fn clear(c: *Cache) void {
        c.session_seq += 1;
        if (c.worker_started) {
            c.mutex.lockUncancelable(c.io);
            c.active_seq = c.session_seq;
            c.freeAllQueued();
            c.wake_scheduled = false;
            c.mutex.unlock(c.io);
        }
        c.freeEntries();
        c.entries.clearRetainingCapacity();
        c.freeQueuedKeys();
        c.queued.clearRetainingCapacity();
    }

    fn insert(c: *Cache, owned_path: []u8, meta: Meta) bool {
        assert(c.capacity > 0);
        if (c.entries.getPtr(owned_path)) |existing| {
            existing.meta = meta;
            existing.access_seq = c.access_seq;
            c.access_seq += 1;
            c.gpa.free(owned_path);
            return true;
        }
        if (c.entries.count() >= c.capacity) {
            c.evictLru();
        }
        c.entries.put(c.gpa, owned_path, .{
            .meta = meta,
            .access_seq = c.access_seq,
        }) catch return false;
        c.access_seq += 1;
        assert(c.entries.count() <= c.capacity);
        return true;
    }

    fn evictLru(c: *Cache) void {
        const vals = c.entries.values();
        assert(vals.len > 0);
        var victim: usize = 0;
        var oldest = vals[0].access_seq;
        for (vals[1..], 1..) |v, i| {
            if (v.access_seq < oldest) {
                oldest = v.access_seq;
                victim = i;
            }
        }
        const victim_key = c.entries.keys()[victim];
        c.entries.swapRemoveAt(victim);
        c.gpa.free(victim_key);
    }

    fn freeAllQueued(c: *Cache) void {
        for (c.pending_jobs.items[c.pending_head..]) |job| c.gpa.free(job.path);
        c.pending_head = 0;
        c.pending_jobs.clearRetainingCapacity();
        for (c.ready.items) |res| c.gpa.free(res.path);
        c.ready.clearRetainingCapacity();
    }

    fn freeEntries(c: *Cache) void {
        for (c.entries.keys()) |k| c.gpa.free(k);
    }

    fn freeQueuedKeys(c: *Cache) void {
        var it = c.queued.keyIterator();
        while (it.next()) |k| c.gpa.free(k.*);
    }

    fn hasCurrentJobLocked(c: *const Cache) bool {
        for (c.pending_jobs.items[c.pending_head..]) |job| {
            if (job.seq == c.active_seq) return true;
        }
        return false;
    }

    fn run(c: *Cache) void {
        if (builtin.os.tag == .macos) {
            _ = pthread_set_qos_class_self_np(qos_class_user_initiated, 0);
        }
        while (!c.stopped) {
            var job: Job = undefined;
            {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                while (!c.stopped and c.pending_head >= c.pending_jobs.items.len) {
                    c.cond.waitUncancelable(c.io, &c.mutex);
                }
                if (c.stopped) return;
                job = c.pending_jobs.items[c.pending_head];
                c.pending_head += 1;
                if (c.pending_head == c.pending_jobs.items.len) {
                    c.pending_head = 0;
                    c.pending_jobs.clearRetainingCapacity();
                }
                if (job.seq != c.active_seq) {
                    c.gpa.free(job.path);
                    continue;
                }
            }
            const meta = c.stat_fn(c.stat_ctx, job.path, job.is_file);
            var should_wake = false;
            var wake: Wake = .{};
            {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                if (c.stopped or job.seq != c.active_seq) {
                    c.gpa.free(job.path);
                    continue;
                }
                c.ready.append(c.gpa, .{
                    .seq = job.seq,
                    .path = job.path,
                    .meta = meta,
                }) catch {
                    c.gpa.free(job.path);
                    continue;
                };
                const has_more = c.hasCurrentJobLocked();
                if ((!has_more or c.ready.items.len >= max_batch) and !c.wake_scheduled) {
                    c.wake_scheduled = true;
                    should_wake = true;
                    wake = c.wake;
                }
            }
            if (should_wake) wake.wake(wake.ctx);
        }
    }
};

const t = std.testing;

test "row_meta cache stats asynchronously, wakes, caches hits, and evicts LRU" {
    const Spy = struct {
        calls: std.atomic.Value(usize) = .init(0),
        sem: std.Io.Semaphore = .{ .permits = 0 },

        fn statFn(ctx: ?*anyopaque, path: []const u8, is_file: bool) Meta {
            const spy: *@This() = @ptrCast(@alignCast(ctx));
            _ = spy.calls.fetchAdd(1, .acq_rel);
            return .{ .size = if (is_file) path.len else null, .modified = 1700000000 };
        }

        fn wake(ctx: ?*anyopaque) void {
            const spy: *@This() = @ptrCast(@alignCast(ctx));
            spy.sem.post(t.io);
        }
    };

    var spy: Spy = .{};
    var cache: Cache = .init(t.allocator);
    cache.capacity = 2;
    defer cache.deinit();
    cache.startWorkerWith(t.io, &spy, Spy.statFn, .{ .ctx = &spy, .wake = Spy.wake });

    // First lookup misses and enqueues; duplicate lookup does not re-enqueue.
    try t.expect(cache.lookupOrEnqueue("/tmp/a.txt", true) == null);
    try t.expect(cache.lookupOrEnqueue("/tmp/a.txt", true) == null);
    spy.sem.waitUncancelable(t.io);
    try t.expect(cache.poll());
    try t.expectEqual(@as(usize, 1), spy.calls.load(.acquire));

    // Cached hit returns immediately with zero extra stat calls.
    const a = cache.lookupOrEnqueue("/tmp/a.txt", true).?;
    try t.expectEqual(@as(?u64, "/tmp/a.txt".len), a.size);
    try t.expectEqual(@as(?i64, 1700000000), a.modified);
    try t.expectEqual(@as(usize, 1), spy.calls.load(.acquire));

    // Fill capacity with /tmp/b.txt, touch /tmp/a.txt so /tmp/b.txt becomes LRU.
    try t.expect(cache.lookupOrEnqueue("/tmp/b.txt", true) == null);
    spy.sem.waitUncancelable(t.io);
    try t.expect(cache.poll());
    _ = cache.lookupOrEnqueue("/tmp/a.txt", true).?;

    // Inserting /tmp/c.txt evicts /tmp/b.txt while keeping /tmp/a.txt.
    try t.expect(cache.lookupOrEnqueue("/tmp/c.txt", false) == null);
    spy.sem.waitUncancelable(t.io);
    try t.expect(cache.poll());
    try t.expectEqual(@as(usize, 2), cache.count());
    try t.expect(cache.lookupOrEnqueue("/tmp/a.txt", true) != null);
    const c_meta = cache.lookupOrEnqueue("/tmp/c.txt", false).?;
    try t.expectEqual(@as(?u64, null), c_meta.size);
    try t.expect(cache.lookupOrEnqueue("/tmp/b.txt", true) == null);
    spy.sem.waitUncancelable(t.io);
    _ = cache.poll();
}
