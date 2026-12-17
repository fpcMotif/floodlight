const std = @import("std");
const builtin = @import("builtin");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const mac = @import("mac.zig");

pub const max_icons: usize = 64;
pub const max_kept_thumbnails: usize = 16;
const max_transient_images: usize = 32;
const max_transient_bytes: usize = 8 * 1024 * 1024;
const max_seen: usize = max_icons * 4;
const max_batch: usize = 16;
const worker_batch: usize = 8;

extern "c" fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;
const qos_class_utility: c_uint = 0x11;
const worker_qos_class: c_uint = qos_class_utility;

pub const Kind = enum { app, file, folder, unknown };

pub const Image = struct {
    key: []const u8,
    pixels: ui.ImageSource.Pixels,
};

pub const FetchFn = *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, path: []const u8, px: f64) ?mac.Icon;
pub const DecodeFn = *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, bytes: []const u8, max_w: u32, max_h: u32) ?mac.Icon;

pub const Wake = struct {
    ctx: ?*anyopaque = null,
    wake: *const fn (?*anyopaque) void = noWake,
};

fn noWake(_: ?*anyopaque) void {}

fn noFetch(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
    return null;
}

fn noDecode(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: u32, _: u32) ?mac.Icon {
    return null;
}

pub fn keyFor(buf: []u8, path: []const u8, kind: Kind) ?[]const u8 {
    if (path.len == 0) return null;
    const stripped = std.mem.trimEnd(u8, path, "/");
    const trimmed = if (stripped.len > 0) stripped else "/";
    const raw = std.fs.path.extension(trimmed);
    const ext = if (raw.len > 1) raw[1..] else "";
    if (kind == .app or std.ascii.eqlIgnoreCase(ext, "app")) {
        return std.fmt.bufPrint(buf, "app:{s}", .{trimmed}) catch null;
    }
    if (kind == .folder) return "folder";
    if (kind == .file) {
        if (4 + ext.len > buf.len) return null;
        @memcpy(buf[0..4], "ext:");
        for (ext, 0..) |ch, i| buf[4 + i] = std.ascii.toLower(ch);
        return buf[0 .. 4 + ext.len];
    }
    return std.fmt.bufPrint(buf, "path:{s}", .{trimmed}) catch null;
}

pub const Cache = struct {
    const SeenState = enum { queued, failed };
    const Bucket = enum { icon, kept_image, transient_image };

    const Payload = union(enum) {
        path,
        encoded: struct {
            bytes: []u8,
            max_w: u32,
            max_h: u32,
        },

        fn deinit(p: Payload, gpa: std.mem.Allocator) void {
            switch (p) {
                .path => {},
                .encoded => |e| gpa.free(e.bytes),
            }
        }
    };

    const Job = struct {
        bucket: Bucket,
        seq: u64,
        key_len: usize,
        buf: []u8,
        payload: Payload,

        fn key(j: Job) []const u8 {
            return j.buf[0..j.key_len];
        }

        fn path(j: Job) []const u8 {
            return j.buf[j.key_len..];
        }

        fn deinit(j: Job, gpa: std.mem.Allocator) void {
            gpa.free(j.buf);
            j.payload.deinit(gpa);
        }
    };

    const Result = struct {
        bucket: Bucket,
        seq: u64,
        key_len: usize,
        buf: []u8,
        icon: ?mac.Icon,

        fn key(r: Result) []const u8 {
            return r.buf[0..r.key_len];
        }
    };

    gpa: std.mem.Allocator,
    icon_px: f64,
    entries: std.StringHashMapUnmanaged(mac.Icon) = .empty,
    seen: std.StringHashMapUnmanaged(SeenState) = .empty,
    kept_images: std.StringHashMapUnmanaged(mac.Icon) = .empty,
    kept_seen: std.StringHashMapUnmanaged(SeenState) = .empty,
    transient_images: std.StringArrayHashMapUnmanaged(mac.Icon) = .empty,
    transient_seen: std.StringHashMapUnmanaged(SeenState) = .empty,
    transient_bytes: usize = 0,
    in_flight: usize = 0,
    kept_in_flight: usize = 0,
    transient_in_flight: usize = 0,
    session_seq: u64 = 1,
    worker_started: bool = false,

    io: std.Io = undefined,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    stopped: std.atomic.Value(bool) = .init(false),
    active_seq: std.atomic.Value(u64) = .init(1),
    staged_jobs: std.ArrayList(Job) = .empty,
    flush_count: usize = 0,
    pending_jobs: std.ArrayList(Job) = .empty,
    pending_head: usize = 0,
    ready: std.ArrayList(Result) = .empty,
    wake_scheduled: bool = false,
    fetch_ctx: ?*anyopaque = null,
    fetch_fn: FetchFn = noFetch,
    decode_ctx: ?*anyopaque = null,
    decode_fn: DecodeFn = noDecode,
    wake: Wake = .{},

    pub fn init(gpa: std.mem.Allocator, icon_px: f64) Cache {
        var c: Cache = undefined;
        c.initInPlace(gpa, icon_px);
        return c;
    }

    pub fn initInPlace(c: *Cache, gpa: std.mem.Allocator, icon_px: f64) void {
        c.* = .{ .gpa = gpa, .icon_px = icon_px };
    }

    pub fn deinit(c: *Cache) void {
        c.stopWorker();
        c.freeAllQueued();
        c.staged_jobs.deinit(c.gpa);
        c.pending_jobs.deinit(c.gpa);
        c.ready.deinit(c.gpa);
        c.freeMap(&c.entries);
        c.entries.deinit(c.gpa);
        c.freeSeenMap(&c.seen);
        c.seen.deinit(c.gpa);
        c.freeMap(&c.kept_images);
        c.kept_images.deinit(c.gpa);
        c.freeSeenMap(&c.kept_seen);
        c.kept_seen.deinit(c.gpa);
        c.freeTransient();
        c.transient_images.deinit(c.gpa);
        c.freeSeenMap(&c.transient_seen);
        c.transient_seen.deinit(c.gpa);
        c.* = undefined;
    }

    pub fn setDecoder(c: *Cache, decode_ctx: ?*anyopaque, decode_fn: DecodeFn) void {
        c.decode_ctx = decode_ctx;
        c.decode_fn = decode_fn;
    }

    pub fn startWorker(c: *Cache, io: std.Io, fetch_ctx: ?*anyopaque, fetch_fn: FetchFn, wake: Wake) void {
        if (c.worker_started) return;
        c.io = io;
        c.fetch_ctx = fetch_ctx;
        c.fetch_fn = fetch_fn;
        c.wake = wake;
        c.stopped.store(false, .release);
        c.active_seq.store(c.session_seq, .release);
        c.thread = std.Thread.spawn(.{}, run, .{c}) catch |err| {
            if (!builtin.is_test) std.log.err("icons: no worker thread: {s}", .{@errorName(err)});
            return;
        };
        c.worker_started = true;
    }

    pub fn stopWorker(c: *Cache) void {
        const th = c.thread orelse return;
        c.mutex.lockUncancelable(c.io);
        c.stopped.store(true, .release);
        c.cond.signal(c.io);
        c.mutex.unlock(c.io);
        th.join();
        c.thread = null;
        c.worker_started = false;
    }

    pub fn count(c: *const Cache) usize {
        return c.entries.count();
    }

    pub fn keptCount(c: *const Cache) usize {
        return c.kept_images.count();
    }

    pub fn keptBytes(c: *const Cache) usize {
        var total: usize = 0;
        var it = c.kept_images.valueIterator();
        while (it.next()) |ic| total += ic.bgra.len;
        return total;
    }

    pub fn hasPending(c: *const Cache) bool {
        return c.in_flight + c.kept_in_flight + c.transient_in_flight > 0;
    }

    pub fn lookupOrEnqueue(c: *Cache, path: []const u8, kind: Kind) ?Image {
        var key_buf: [4096]u8 = undefined;
        const key = keyFor(&key_buf, path, kind) orelse return null;
        if (c.entries.getEntry(key)) |e| return .{ .key = e.key_ptr.*, .pixels = e.value_ptr.pixels() };
        c.enqueueKey(key, path);
        return null;
    }

    pub fn prefetch(c: *Cache, path: []const u8, kind: Kind) void {
        if (c.lookupOrEnqueue(path, kind) == null) c.flush();
    }

    pub fn flush(c: *Cache) void {
        if (c.staged_jobs.items.len == 0) return;
        if (!c.worker_started) {
            c.rollbackStaged();
            return;
        }
        const ok = blk: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            c.pending_jobs.ensureUnusedCapacity(c.gpa, c.staged_jobs.items.len) catch break :blk false;
            c.pending_jobs.appendSliceAssumeCapacity(c.staged_jobs.items);
            c.staged_jobs.clearRetainingCapacity();
            c.flush_count += 1;
            c.cond.signal(c.io);
            break :blk true;
        };
        if (!ok) c.rollbackStaged();
    }

    pub fn lookupImage(c: *const Cache, key: []const u8) ?Image {
        if (c.kept_images.getEntry(key)) |e| return .{ .key = e.key_ptr.*, .pixels = e.value_ptr.pixels() };
        if (c.transient_images.getEntry(key)) |e| return .{ .key = e.key_ptr.*, .pixels = e.value_ptr.pixels() };
        return null;
    }

    pub fn decodeOrEnqueue(c: *Cache, key: []const u8, bytes: []const u8, max_w: u32, max_h: u32, keep_across_hide: bool) ?Image {
        if (c.lookupImage(key)) |img| return img;
        if (!c.worker_started or bytes.len == 0 or key.len == 0) return null;
        if (c.kept_seen.contains(key) or c.transient_seen.contains(key)) return null;
        if (keep_across_hide and c.kept_images.count() + c.kept_in_flight < max_kept_thumbnails) {
            c.enqueueImage(.kept_image, &c.kept_seen, &c.kept_in_flight, 0, key, bytes, max_w, max_h);
        } else {
            c.enqueueImage(.transient_image, &c.transient_seen, &c.transient_in_flight, c.session_seq, key, bytes, max_w, max_h);
        }
        return null;
    }

    pub fn retainFirstPage(c: *Cache, live_keys: []const []const u8) void {
        for (live_keys) |k| {
            if (c.kept_images.contains(k) or c.kept_images.count() >= max_kept_thumbnails) continue;
            if (c.transient_images.fetchOrderedRemove(k)) |kv| {
                c.transient_bytes -|= kv.value.bgra.len;
                c.kept_images.put(c.gpa, kv.key, kv.value) catch {
                    c.gpa.free(kv.key);
                    kv.value.deinit(c.gpa);
                };
            }
        }
        var dead_keys: [max_kept_thumbnails][]const u8 = undefined;
        var dead_n: usize = 0;
        var it = c.kept_images.keyIterator();
        while (it.next()) |k| {
            if (!containsSlice(live_keys, k.*) and dead_n < dead_keys.len) {
                dead_keys[dead_n] = k.*;
                dead_n += 1;
            }
        }
        for (dead_keys[0..dead_n]) |k| {
            if (c.kept_images.fetchRemove(k)) |old| {
                c.gpa.free(old.key);
                old.value.deinit(c.gpa);
            }
        }
        var dead_seen: [max_seen][]const u8 = undefined;
        var dead_seen_n: usize = 0;
        var sit = c.kept_seen.keyIterator();
        while (sit.next()) |k| {
            if (!containsSlice(live_keys, k.*) and dead_seen_n < dead_seen.len) {
                dead_seen[dead_seen_n] = k.*;
                dead_seen_n += 1;
            }
        }
        for (dead_seen[0..dead_seen_n]) |k| {
            if (c.kept_seen.fetchRemove(k)) |old| c.gpa.free(old.key);
        }
    }

    fn enqueueImage(
        c: *Cache,
        bucket: Bucket,
        seen_map: *std.StringHashMapUnmanaged(SeenState),
        counter: *usize,
        seq: u64,
        key: []const u8,
        bytes: []const u8,
        max_w: u32,
        max_h: u32,
    ) void {
        if (bucket == .transient_image and counter.* >= max_transient_images) return;
        if (seen_map.contains(key) or seen_map.count() >= max_seen) return;
        const buf = c.gpa.dupe(u8, key) catch return;
        const job_bytes = c.gpa.dupe(u8, bytes) catch {
            c.gpa.free(buf);
            return;
        };
        if (!c.stageJob(bucket, seen_map, counter, seq, key, buf, .{ .encoded = .{ .bytes = job_bytes, .max_w = max_w, .max_h = max_h } })) {
            c.gpa.free(job_bytes);
            c.gpa.free(buf);
            return;
        }
        c.flush();
    }

    fn enqueueKey(c: *Cache, key: []const u8, path: []const u8) void {
        if (!c.worker_started) return;
        if (c.entries.count() + c.in_flight >= max_icons) return;
        if (c.seen.contains(key) or c.seen.count() >= max_seen) return;
        const buf = c.gpa.alloc(u8, key.len + path.len) catch return;
        @memcpy(buf[0..key.len], key);
        @memcpy(buf[key.len..], path);
        if (!c.stageJob(.icon, &c.seen, &c.in_flight, c.session_seq, key, buf, .path)) {
            c.gpa.free(buf);
        }
    }

    fn stageJob(
        c: *Cache,
        bucket: Bucket,
        seen_map: *std.StringHashMapUnmanaged(SeenState),
        counter: *usize,
        seq: u64,
        key: []const u8,
        buf: []u8,
        payload: Payload,
    ) bool {
        const seen_key = c.gpa.dupe(u8, key) catch return false;
        seen_map.put(c.gpa, seen_key, .queued) catch {
            c.gpa.free(seen_key);
            return false;
        };
        c.staged_jobs.append(c.gpa, .{
            .bucket = bucket,
            .seq = seq,
            .key_len = key.len,
            .buf = buf,
            .payload = payload,
        }) catch {
            if (seen_map.fetchRemove(key)) |old| c.gpa.free(old.key);
            return false;
        };
        counter.* += 1;
        return true;
    }

    fn rollbackStaged(c: *Cache) void {
        for (c.staged_jobs.items) |job| {
            const key = job.key();
            switch (job.bucket) {
                .icon => {
                    if (c.seen.fetchRemove(key)) |old| c.gpa.free(old.key);
                    c.in_flight -|= 1;
                },
                .kept_image => {
                    if (c.kept_seen.fetchRemove(key)) |old| c.gpa.free(old.key);
                    c.kept_in_flight -|= 1;
                },
                .transient_image => {
                    if (c.transient_seen.fetchRemove(key)) |old| c.gpa.free(old.key);
                    c.transient_in_flight -|= 1;
                },
            }
            job.deinit(c.gpa);
        }
        c.staged_jobs.clearRetainingCapacity();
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
            const added = switch (res.bucket) {
                .icon => c.pollIcon(res),
                .kept_image => c.pollKeptImage(res),
                .transient_image => c.pollTransientImage(res),
            };
            changed = changed or added;
        }
        return changed;
    }

    fn pollIcon(c: *Cache, res: Result) bool {
        defer c.gpa.free(res.buf);
        const key = res.key();
        if (res.seq != c.session_seq) {
            if (res.icon) |ic| ic.deinit(c.gpa);
            return false;
        }
        std.debug.assert(c.in_flight > 0);
        c.in_flight -= 1;
        if (res.icon) |ic| {
            if (c.entries.count() < max_icons and !c.entries.contains(key)) {
                if (c.seen.fetchRemove(key)) |old| {
                    if (c.entries.put(c.gpa, old.key, ic)) |_| {
                        return true;
                    } else |_| {
                        c.gpa.free(old.key);
                    }
                }
            } else if (c.seen.fetchRemove(key)) |old| {
                c.gpa.free(old.key);
            }
            ic.deinit(c.gpa);
            return false;
        }
        if (c.seen.getPtr(key)) |st| st.* = .failed;
        return false;
    }

    fn pollKeptImage(c: *Cache, res: Result) bool {
        defer c.gpa.free(res.buf);
        const key = res.key();
        std.debug.assert(c.kept_in_flight > 0);
        c.kept_in_flight -= 1;
        if (!c.kept_seen.contains(key)) {
            if (res.icon) |ic| ic.deinit(c.gpa);
            return false;
        }
        if (res.icon) |ic| {
            if (c.kept_images.count() < max_kept_thumbnails and !c.kept_images.contains(key)) {
                if (c.kept_seen.fetchRemove(key)) |old| {
                    if (c.kept_images.put(c.gpa, old.key, ic)) |_| {
                        return true;
                    } else |_| {
                        c.gpa.free(old.key);
                    }
                }
            } else if (c.kept_seen.fetchRemove(key)) |old| {
                c.gpa.free(old.key);
            }
            ic.deinit(c.gpa);
            return false;
        }
        if (c.kept_seen.getPtr(key)) |st| st.* = .failed;
        return false;
    }

    fn pollTransientImage(c: *Cache, res: Result) bool {
        defer c.gpa.free(res.buf);
        const key = res.key();
        if (res.seq != c.session_seq) {
            if (res.icon) |ic| ic.deinit(c.gpa);
            return false;
        }
        std.debug.assert(c.transient_in_flight > 0);
        c.transient_in_flight -= 1;
        if (res.icon) |ic| {
            if (!c.transient_images.contains(key) and ic.bgra.len <= max_transient_bytes) {
                while (c.transient_images.count() >= max_transient_images or
                    (c.transient_bytes + ic.bgra.len > max_transient_bytes and c.transient_images.count() > 0))
                {
                    const old_key = c.transient_images.keys()[0];
                    const old_val = c.transient_images.values()[0];
                    std.debug.assert(c.transient_bytes >= old_val.bgra.len);
                    c.transient_bytes -= old_val.bgra.len;
                    c.transient_images.orderedRemoveAt(0);
                    c.gpa.free(old_key);
                    old_val.deinit(c.gpa);
                }
                if (c.transient_seen.fetchRemove(key)) |old| {
                    if (c.transient_images.put(c.gpa, old.key, ic)) |_| {
                        c.transient_bytes += ic.bgra.len;
                        return true;
                    } else |_| {
                        c.gpa.free(old.key);
                    }
                }
            } else if (c.transient_seen.fetchRemove(key)) |old| {
                c.gpa.free(old.key);
            }
            ic.deinit(c.gpa);
            return false;
        }
        if (c.transient_seen.getPtr(key)) |st| st.* = .failed;
        return false;
    }

    pub fn clear(c: *Cache) void {
        c.session_seq += 1;
        c.in_flight = 0;
        c.transient_in_flight = 0;
        c.pruneStagedSession();
        var should_wake = false;
        var wake: Wake = .{};
        if (c.worker_started) {
            c.mutex.lockUncancelable(c.io);
            c.active_seq.store(c.session_seq, .release);
            c.pruneSessionQueuedLocked();
            if (c.ready.items.len > 0 and !c.hasCurrentJobLocked() and !c.wake_scheduled) {
                c.wake_scheduled = true;
                should_wake = true;
                wake = c.wake;
            }
            c.mutex.unlock(c.io);
        }
        c.freeMap(&c.entries);
        c.entries.clearRetainingCapacity();
        c.freeSeenMap(&c.seen);
        c.seen.clearRetainingCapacity();
        c.freeTransient();
        c.transient_images.clearRetainingCapacity();
        c.freeSeenMap(&c.transient_seen);
        c.transient_seen.clearRetainingCapacity();
        if (should_wake) wake.wake(wake.ctx);
    }

    fn freeAllQueued(c: *Cache) void {
        for (c.staged_jobs.items) |job| job.deinit(c.gpa);
        c.staged_jobs.clearRetainingCapacity();
        for (c.pending_jobs.items[c.pending_head..]) |job| job.deinit(c.gpa);
        c.pending_head = 0;
        c.pending_jobs.clearRetainingCapacity();
        for (c.ready.items) |res| {
            c.gpa.free(res.buf);
            if (res.icon) |ic| ic.deinit(c.gpa);
        }
        c.ready.clearRetainingCapacity();
    }

    fn pruneStagedSession(c: *Cache) void {
        var write_job: usize = 0;
        for (c.staged_jobs.items) |job| {
            if (job.bucket == .kept_image) {
                c.staged_jobs.items[write_job] = job;
                write_job += 1;
            } else {
                job.deinit(c.gpa);
            }
        }
        c.staged_jobs.items.len = write_job;
    }

    fn pruneSessionQueuedLocked(c: *Cache) void {
        var write_job: usize = 0;
        for (c.pending_jobs.items[c.pending_head..]) |job| {
            if (job.bucket == .kept_image) {
                c.pending_jobs.items[write_job] = job;
                write_job += 1;
            } else {
                job.deinit(c.gpa);
            }
        }
        c.pending_head = 0;
        c.pending_jobs.items.len = write_job;

        var write_res: usize = 0;
        for (c.ready.items) |res| {
            if (res.bucket == .kept_image) {
                c.ready.items[write_res] = res;
                write_res += 1;
            } else {
                c.gpa.free(res.buf);
                if (res.icon) |ic| ic.deinit(c.gpa);
            }
        }
        c.ready.items.len = write_res;
        if (write_res == 0) c.wake_scheduled = false;
    }

    fn freeMap(c: *Cache, map: *std.StringHashMapUnmanaged(mac.Icon)) void {
        var it = map.iterator();
        while (it.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit(c.gpa);
        }
    }

    fn freeTransient(c: *Cache) void {
        for (c.transient_images.keys(), c.transient_images.values()) |k, v| {
            c.gpa.free(k);
            v.deinit(c.gpa);
        }
        c.transient_bytes = 0;
    }

    fn freeSeenMap(c: *Cache, map: *std.StringHashMapUnmanaged(SeenState)) void {
        var it = map.keyIterator();
        while (it.next()) |k| c.gpa.free(k.*);
    }

    fn isJobLive(c: *const Cache, bucket: Bucket, seq: u64) bool {
        return switch (bucket) {
            .kept_image => true,
            .icon, .transient_image => seq == c.active_seq.load(.acquire),
        };
    }

    fn hasCurrentJobLocked(c: *const Cache) bool {
        for (c.pending_jobs.items[c.pending_head..]) |job| {
            if (c.isJobLive(job.bucket, job.seq)) return true;
        }
        return false;
    }

    fn run(c: *Cache) void {
        if (builtin.os.tag == .macos) _ = pthread_set_qos_class_self_np(worker_qos_class, 0);
        var jobs: [worker_batch]Job = undefined;
        var results: [worker_batch]Result = undefined;
        while (!c.stopped.load(.acquire)) {
            var job_count: usize = 0;
            {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                while (!c.stopped.load(.acquire) and c.pending_head >= c.pending_jobs.items.len) {
                    c.cond.waitUncancelable(c.io, &c.mutex);
                }
                if (c.stopped.load(.acquire)) return;
                while (job_count < worker_batch and c.pending_head < c.pending_jobs.items.len) {
                    const job = c.pending_jobs.items[c.pending_head];
                    c.pending_head += 1;
                    if (!c.isJobLive(job.bucket, job.seq)) {
                        job.deinit(c.gpa);
                        continue;
                    }
                    jobs[job_count] = job;
                    job_count += 1;
                }
                if (c.pending_head == c.pending_jobs.items.len) {
                    c.pending_head = 0;
                    c.pending_jobs.clearRetainingCapacity();
                }
            }
            if (job_count == 0) continue;

            var res_count: usize = 0;
            for (jobs[0..job_count]) |job| {
                if (c.stopped.load(.acquire) or !c.isJobLive(job.bucket, job.seq)) {
                    job.deinit(c.gpa);
                    continue;
                }
                const icon = switch (job.payload) {
                    .path => c.fetch_fn(c.fetch_ctx, c.gpa, job.path(), c.icon_px),
                    .encoded => |e| c.decode_fn(c.decode_ctx, c.gpa, e.bytes, e.max_w, e.max_h),
                };
                job.payload.deinit(c.gpa);
                results[res_count] = .{
                    .bucket = job.bucket,
                    .seq = job.seq,
                    .key_len = job.key_len,
                    .buf = job.buf,
                    .icon = icon,
                };
                res_count += 1;
            }
            if (res_count == 0) continue;

            var should_wake = false;
            var wake: Wake = .{};
            {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                const stopped = c.stopped.load(.acquire);
                for (results[0..res_count]) |res| {
                    if (stopped or !c.isJobLive(res.bucket, res.seq)) {
                        c.gpa.free(res.buf);
                        if (res.icon) |ic| ic.deinit(c.gpa);
                        continue;
                    }
                    c.ready.append(c.gpa, res) catch {
                        c.gpa.free(res.buf);
                        if (res.icon) |ic| ic.deinit(c.gpa);
                        continue;
                    };
                }
                const has_more = c.hasCurrentJobLocked();
                if (!stopped and c.ready.items.len > 0 and (!has_more or c.ready.items.len >= max_batch) and !c.wake_scheduled) {
                    c.wake_scheduled = true;
                    should_wake = true;
                    wake = c.wake;
                }
            }
            if (should_wake) wake.wake(wake.ctx);
        }
    }
};

fn containsSlice(list: []const []const u8, target: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, target)) return true;
    return false;
}

const t = std.testing;

test "keyFor normalizes bundles, folders, extensions, and unknown paths" {
    var buf: [256]u8 = undefined;
    try t.expect(keyFor(&buf, "", .file) == null);
    try t.expectEqualStrings("app:/Applications/Calendar.app", keyFor(&buf, "/Applications/Calendar.app", .app).?);
    try t.expectEqualStrings("app:/Applications/Calendar.app", keyFor(&buf, "/Applications/Calendar.app/", .unknown).?);
    try t.expectEqualStrings("app:/Applications/Notes.APP", keyFor(&buf, "/Applications/Notes.APP", .unknown).?);
    try t.expectEqualStrings("folder", keyFor(&buf, "/Users/f/alpha", .folder).?);
    try t.expectEqualStrings("folder", keyFor(&buf, "/Users/f/beta.dir/", .folder).?);
    try t.expectEqualStrings("folder", keyFor(&buf, "/", .folder).?);
    try t.expectEqualStrings("ext:pdf", keyFor(&buf, "/Users/f/first.pdf", .file).?);
    try t.expectEqualStrings("ext:pdf", keyFor(&buf, "/Users/f/SECOND.PDF", .file).?);
    try t.expectEqualStrings("ext:", keyFor(&buf, "/Users/f/.gitignore", .file).?);
    try t.expectEqualStrings("ext:", keyFor(&buf, "/Users/f/README", .file).?);
    try t.expectEqualStrings("path:/Users/f/Makefile", keyFor(&buf, "/Users/f/Makefile", .unknown).?);

    var tiny: [4]u8 = undefined;
    try t.expect(keyFor(&tiny, "/Applications/Calendar.app", .app) == null);
    try t.expect(keyFor(&tiny, "/Users/f/first.pdf", .file) == null);
    try t.expect(keyFor(&tiny, "/Users/f/Makefile", .unknown) == null);
}

test "Cache worker runs at utility QoS" {
    try t.expectEqual(qos_class_utility, worker_qos_class);
}

test "lookupOrEnqueue stages misses and flushes in one batch" {
    const Mock = struct {
        io: std.Io,
        fetches: std.atomic.Value(usize) = .init(0),
        wakes: std.Io.Semaphore = .{ .permits = 0 },

        fn fetch(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            _ = m.fetches.fetchAdd(1, .seq_cst);
            const buf = gpa.alloc(u8, 4) catch return null;
            @memset(buf, 0xFF);
            return .{ .bgra = buf, .width = 1, .height = 1 };
        }

        fn wake(ctx: ?*anyopaque) void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            m.wakes.post(m.io);
        }
    };

    var mock: Mock = .{ .io = t.io };
    var cache: Cache = .init(t.allocator, 64);
    defer cache.deinit();
    cache.startWorker(t.io, &mock, Mock.fetch, .{ .ctx = &mock, .wake = Mock.wake });

    const paths = [_][]const u8{
        "/Applications/Alpha.app",
        "/Applications/Beta.app",
        "/Applications/Gamma.app",
        "/Applications/Delta.app",
        "/Applications/Epsilon.app",
    };
    for (paths) |p| try t.expect(cache.lookupOrEnqueue(p, .app) == null);
    // Repeated lookups before flush deduplicate without staging extra jobs.
    for (paths) |p| try t.expect(cache.lookupOrEnqueue(p, .app) == null);

    try t.expectEqual(@as(usize, paths.len), cache.staged_jobs.items.len);
    try t.expectEqual(@as(usize, 0), cache.flush_count);
    try t.expectEqual(@as(usize, 0), mock.fetches.load(.seq_cst));
    try t.expect(cache.hasPending());

    cache.flush();
    try t.expectEqual(@as(usize, 0), cache.staged_jobs.items.len);
    try t.expectEqual(@as(usize, 1), cache.flush_count);

    // Flushing with nothing staged is a no-op.
    cache.flush();
    try t.expectEqual(@as(usize, 1), cache.flush_count);

    while (cache.hasPending()) {
        mock.wakes.waitUncancelable(t.io);
        _ = cache.poll();
    }
    try t.expectEqual(@as(usize, paths.len), cache.count());
    try t.expectEqual(@as(usize, paths.len), mock.fetches.load(.seq_cst));
}

test "clear prunes staged, pending, and in-flight stale session jobs" {
    const Mock = struct {
        io: std.Io,
        entered: std.Io.Semaphore = .{ .permits = 0 },
        gate: std.Io.Semaphore = .{ .permits = 0 },
        fetches: std.atomic.Value(usize) = .init(0),
        wakes: std.Io.Semaphore = .{ .permits = 0 },

        fn fetch(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            const n = m.fetches.fetchAdd(1, .seq_cst);
            if (n == 0) {
                m.entered.post(m.io);
                m.gate.waitUncancelable(m.io);
            }
            const buf = gpa.alloc(u8, 4) catch return null;
            @memset(buf, 0xAA);
            return .{ .bgra = buf, .width = 1, .height = 1 };
        }

        fn wake(ctx: ?*anyopaque) void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            m.wakes.post(m.io);
        }
    };

    var mock: Mock = .{ .io = t.io };
    var cache: Cache = .init(t.allocator, 64);
    defer cache.deinit();
    defer mock.gate.post(t.io);
    cache.startWorker(t.io, &mock, Mock.fetch, .{ .ctx = &mock, .wake = Mock.wake });

    // Start one job in flight on the worker.
    cache.prefetch("/Applications/Stale.app", .app);
    mock.entered.waitUncancelable(t.io);

    // Stage additional misses without flushing.
    try t.expect(cache.lookupOrEnqueue("/Applications/StagedOne.app", .app) == null);
    try t.expect(cache.lookupOrEnqueue("/Applications/StagedTwo.app", .app) == null);
    try t.expectEqual(@as(usize, 2), cache.staged_jobs.items.len);

    // Clearing prunes staged jobs and invalidates the in-flight session.
    cache.clear();
    try t.expectEqual(@as(usize, 0), cache.staged_jobs.items.len);
    try t.expect(!cache.hasPending());

    mock.gate.post(t.io);

    // Enqueue a fresh job in the new session and verify only it lands in the cache.
    cache.prefetch("/Applications/Fresh.app", .app);
    while (cache.hasPending()) {
        mock.wakes.waitUncancelable(t.io);
        _ = cache.poll();
    }
    try t.expectEqual(@as(usize, 1), cache.count());
    try t.expect(cache.entries.contains("app:/Applications/Fresh.app"));
    try t.expect(!cache.entries.contains("app:/Applications/Stale.app"));
    try t.expect(!cache.entries.contains("app:/Applications/StagedOne.app"));
}

test "prefetch wakes worker immediately and worker handles multiple batches" {
    const Mock = struct {
        io: std.Io,
        fetches: std.atomic.Value(usize) = .init(0),
        wakes: std.Io.Semaphore = .{ .permits = 0 },

        fn fetch(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            _ = m.fetches.fetchAdd(1, .seq_cst);
            const buf = gpa.alloc(u8, 4) catch return null;
            @memset(buf, 0x55);
            return .{ .bgra = buf, .width = 1, .height = 1 };
        }

        fn wake(ctx: ?*anyopaque) void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            m.wakes.post(m.io);
        }
    };

    var mock: Mock = .{ .io = t.io };
    var cache: Cache = .init(t.allocator, 64);
    defer cache.deinit();
    cache.startWorker(t.io, &mock, Mock.fetch, .{ .ctx = &mock, .wake = Mock.wake });

    cache.prefetch("/Applications/Immediate.app", .app);
    try t.expectEqual(@as(usize, 0), cache.staged_jobs.items.len);
    try t.expectEqual(@as(usize, 1), cache.flush_count);
    while (cache.hasPending()) {
        mock.wakes.waitUncancelable(t.io);
        _ = cache.poll();
    }
    try t.expectEqual(@as(usize, 1), cache.count());

    // Queue more than worker_batch items and flush once.
    var path_buf: [64]u8 = undefined;
    const extra: usize = worker_batch + 4;
    for (0..extra) |i| {
        const p = try std.fmt.bufPrint(&path_buf, "/Applications/Batch{d}.app", .{i});
        try t.expect(cache.lookupOrEnqueue(p, .app) == null);
    }
    cache.flush();
    try t.expectEqual(@as(usize, 2), cache.flush_count);
    while (cache.hasPending()) {
        mock.wakes.waitUncancelable(t.io);
        _ = cache.poll();
    }
    try t.expectEqual(@as(usize, 1 + extra), cache.count());
    try t.expectEqual(@as(usize, 1 + extra), mock.fetches.load(.seq_cst));
}

test "decodeOrEnqueue handles kept and transient buckets across clear and failed fetches" {
    const Mock = struct {
        io: std.Io,
        fail: bool = false,
        wakes: std.Io.Semaphore = .{ .permits = 0 },

        fn fetch(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: []const u8, _: f64) ?mac.Icon {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            if (m.fail) return null;
            const buf = gpa.alloc(u8, 4) catch return null;
            @memset(buf, 0x33);
            return .{ .bgra = buf, .width = 1, .height = 1 };
        }

        fn decode(_: ?*anyopaque, gpa: std.mem.Allocator, bytes: []const u8, _: u32, _: u32) ?mac.Icon {
            if (bytes.len == 0) return null;
            const buf = gpa.alloc(u8, 4) catch return null;
            @memset(buf, bytes[0]);
            return .{ .bgra = buf, .width = 1, .height = 1 };
        }

        fn wake(ctx: ?*anyopaque) void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            m.wakes.post(m.io);
        }
    };

    var mock: Mock = .{ .io = t.io };
    var cache: Cache = .init(t.allocator, 64);
    defer cache.deinit();
    cache.setDecoder(&mock, Mock.decode);
    cache.startWorker(t.io, &mock, Mock.fetch, .{ .ctx = &mock, .wake = Mock.wake });

    try t.expect(cache.decodeOrEnqueue("kept.1", "K", 16, 16, true) == null);
    try t.expect(cache.decodeOrEnqueue("trans.1", "T", 16, 16, false) == null);
    while (cache.hasPending()) {
        mock.wakes.waitUncancelable(t.io);
        _ = cache.poll();
    }
    try t.expectEqual(@as(usize, 1), cache.keptCount());
    try t.expect(cache.lookupImage("kept.1") != null);
    try t.expect(cache.lookupImage("trans.1") != null);

    // clear() drops transient images while preserving kept thumbnails.
    cache.clear();
    try t.expectEqual(@as(usize, 1), cache.keptCount());
    try t.expect(cache.lookupImage("kept.1") != null);
    try t.expect(cache.lookupImage("trans.1") == null);

    // Failed icon fetches are recorded as failed and do not re-stage.
    mock.fail = true;
    cache.prefetch("/Applications/Broken.app", .app);
    while (cache.hasPending()) {
        mock.wakes.waitUncancelable(t.io);
        _ = cache.poll();
    }
    try t.expectEqual(@as(usize, 0), cache.count());
    try t.expect(cache.lookupOrEnqueue("/Applications/Broken.app", .app) == null);
    try t.expectEqual(@as(usize, 0), cache.staged_jobs.items.len);
}
