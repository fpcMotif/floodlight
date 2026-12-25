//! Directory walk straight on the kernel's bulk-listing call.
//!
//! macOS: `getattrlistbulk(2)` returns name and type for a whole batch of
//! entries per syscall, with no `stat` per file. Linux: `getdents64(2)`, the
//! same shape, so the engine can be built and benchmarked off a Mac.
//!
//! The walk is depth-first and recursive, holding one directory fd per level,
//! and every child is opened with `openat` relative to its parent. No full
//! path is ever built or handed to the kernel, so no path lookup is repeated.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const sys = @import("sys.zig");
const index = @import("index.zig");
const assert = std.debug.assert;

pub const max_scan_depth: u16 = 64;
pub const max_workers: u8 = 4;
const max_batches_per_dir: u32 = 1_048_576;
const max_walk_steps: u32 = std.math.maxInt(u32);
const worker_stack_size = 256 * 1024;

pub const Options = struct {
    /// Dotfiles and dot-directories: what Finder and Spotlight hide.
    skip_hidden: bool = true,
    /// Bound on recursion, and so on open descriptors.
    max_depth: u16 = 48,
    /// Worker threads for parallel subtree walks; 0 picks automatically up to `max_workers`.
    workers: u8 = 0,
};

/// Directory names never worth descending into for a launcher: generated,
/// enormous, and never what someone types a name to find.
const pruned = [_][]const u8{
    "node_modules", "DerivedData", "__pycache__", "Caches",
    "target",       "build",       ".build",      "Pods",
};

fn isPruned(name: []const u8) bool {
    for (pruned) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

const buffer_len = 64 * 1024;

pub fn scan(b: *index.Builder, root: []const u8, opts: Options) !void {
    try b.setRoot(root);

    const fd = try sys.openRoot(root);
    defer sys.close(fd);

    // One buffer serves every level: each directory is drained into the
    // builder before any child is opened.
    const buf = try b.gpa.alignedAlloc(u8, .@"8", buffer_len);
    defer b.gpa.free(buf);

    try walk(b, fd, buf, opts);
}

const Frame = struct {
    fd: posix.fd_t,
    next_id: u32,
    end_id: u32,
};

fn resolveWorkers(opts: Options, child_dirs: usize) usize {
    if (opts.workers == 1 or child_dirs <= 1) return 1;
    const requested: usize = if (opts.workers == 0)
        (std.Thread.getCpuCount() catch 1)
    else
        opts.workers;
    const capped = @min(requested, @as(usize, max_workers));
    const count = @max(1, @min(capped, child_dirs));
    assert(count >= 1 and count <= max_workers);
    return count;
}

const TaskResult = struct {
    worker_idx: u8 = 0,
    start: u32 = 0,
    end: u32 = 0,
};

const Worker = struct {
    builder: index.Builder,
    buf: []align(8) u8,
    err: ?anyerror = null,
};

const Shared = struct {
    dest: *const index.Builder,
    root_fd: posix.fd_t,
    tasks: []const u32,
    results: []TaskResult,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    depth_limit: u16,
    opts: Options,
};

fn walk(
    b: *index.Builder,
    root_fd: posix.fd_t,
    buf: []align(8) u8,
    opts: Options,
) !void {
    assert(buf.len == buffer_len);
    const depth_limit = @min(opts.max_depth, max_scan_depth);
    const first = b.count();
    try listing.drain(b, root_fd, index.no_parent, buf, opts);
    const last = b.count();
    if (depth_limit <= 1 or first == last) return;

    var dir_count: usize = 0;
    var id = first;
    while (id < last) : (id += 1) {
        if (b.isDir(id)) dir_count += 1;
    }
    if (dir_count == 0) return;

    const worker_count = resolveWorkers(opts, dir_count);
    if (worker_count <= 1) {
        try walkFromFrames(b, root_fd, first, last, buf, depth_limit, opts);
        return;
    }
    try walkParallel(b, root_fd, first, last, dir_count, worker_count, buf, depth_limit, opts);
}

fn walkFromFrames(
    b: *index.Builder,
    start_fd: posix.fd_t,
    first: u32,
    last: u32,
    buf: []align(8) u8,
    depth_limit: u16,
    opts: Options,
) !void {
    assert(buf.len == buffer_len);
    assert(depth_limit >= 1 and depth_limit <= max_scan_depth);
    var stack: [max_scan_depth]Frame = undefined;
    stack[0] = .{ .fd = start_fd, .next_id = first, .end_id = last };
    var top: u16 = 1;
    defer while (top > 1) {
        top -= 1;
        sys.close(stack[top].fd);
    };

    for (0..max_walk_steps) |_| {
        if (top == 0) break;
        assert(top <= depth_limit);
        const frame = &stack[top - 1];
        if (frame.next_id >= frame.end_id) {
            top -= 1;
            if (top > 0) sys.close(stack[top].fd);
            continue;
        }
        const id = frame.next_id;
        frame.next_id += 1;
        if (!b.isDir(id)) continue;
        const child = sys.openat(frame.fd, b.name(id), .dir) catch continue;
        const child_first = b.count();
        listing.drain(b, child, id, buf, opts) catch |err| {
            sys.close(child);
            return err;
        };
        const child_last = b.count();
        if (top < depth_limit and child_first < child_last) {
            stack[top] = .{ .fd = child, .next_id = child_first, .end_id = child_last };
            top += 1;
        } else {
            sys.close(child);
        }
    }
    assert(top == 0);
}

fn walkParallel(
    b: *index.Builder,
    root_fd: posix.fd_t,
    first: u32,
    last: u32,
    dir_count: usize,
    worker_count: usize,
    main_buf: []align(8) u8,
    depth_limit: u16,
    opts: Options,
) !void {
    assert(worker_count >= 2 and worker_count <= max_workers);
    assert(dir_count >= worker_count);
    assert(depth_limit > 1);

    const tasks = try b.gpa.alloc(u32, dir_count);
    defer b.gpa.free(tasks);
    var ti: usize = 0;
    var id = first;
    while (id < last) : (id += 1) {
        if (b.isDir(id)) {
            tasks[ti] = id;
            ti += 1;
        }
    }
    assert(ti == dir_count);

    const results = try b.gpa.alloc(TaskResult, dir_count);
    defer b.gpa.free(results);
    @memset(results, .{});

    var workers: [max_workers]Worker = undefined;
    var initialized: usize = 0;
    defer for (0..initialized) |wi| {
        workers[wi].builder.deinit();
        if (wi > 0) b.gpa.free(workers[wi].buf);
    };

    const per_worker_entries = if (b.parent.capacity >= worker_count * 64)
        b.parent.capacity / worker_count
    else
        0;
    const per_worker_names = if (per_worker_entries > 0)
        b.names.capacity / worker_count
    else
        0;

    for (0..worker_count) |wi| {
        const wbuf = if (wi == 0)
            main_buf
        else
            try b.gpa.alignedAlloc(u8, .@"8", buffer_len);
        workers[wi] = .{
            .builder = index.Builder.init(b.gpa),
            .buf = wbuf,
        };
        initialized = wi + 1;
        if (per_worker_entries > 0) {
            try workers[wi].builder.reserve(per_worker_entries, per_worker_names);
        }
    }

    var shared: Shared = .{
        .dest = b,
        .root_fd = root_fd,
        .tasks = tasks,
        .results = results,
        .depth_limit = depth_limit,
        .opts = opts,
    };

    var handles: [max_workers]?std.Thread = @splat(null);
    for (1..worker_count) |wi| {
        handles[wi] = std.Thread.spawn(
            .{ .stack_size = worker_stack_size },
            workerMain,
            .{ &shared, &workers[wi], @as(u8, @intCast(wi)) },
        ) catch null;
    }
    workerMain(&shared, &workers[0], 0);
    for (1..worker_count) |wi| {
        if (handles[wi]) |h| h.join();
    }

    for (workers[0..worker_count]) |w| {
        if (w.err) |e| return e;
    }

    var added_entries: usize = 0;
    var added_names: usize = 0;
    for (workers[0..worker_count]) |w| {
        added_entries += w.builder.count();
        added_names += w.builder.names.items.len;
    }
    if (added_entries > 0) {
        try b.reserve(b.count() + added_entries, b.names.items.len + added_names);
    }

    for (tasks, results) |root_id, res| {
        if (res.start == res.end) continue;
        try b.appendSubtree(root_id, &workers[res.worker_idx].builder, res.start, res.end);
    }
}

fn workerMain(shared: *Shared, w: *Worker, worker_idx: u8) void {
    assert(w.buf.len == buffer_len);
    assert(shared.depth_limit > 1);
    const subtree_limit = shared.depth_limit - 1;
    while (!shared.failed.load(.acquire)) {
        const task_idx = shared.next.fetchAdd(1, .monotonic);
        if (task_idx >= shared.tasks.len) break;
        const root_id = shared.tasks[task_idx];
        const start = w.builder.count();
        walkChildDir(
            &w.builder,
            shared.root_fd,
            shared.dest.name(root_id),
            w.buf,
            subtree_limit,
            shared.opts,
        ) catch |err| {
            w.err = err;
            shared.failed.store(true, .release);
            return;
        };
        const end = w.builder.count();
        shared.results[task_idx] = .{
            .worker_idx = worker_idx,
            .start = start,
            .end = end,
        };
    }
}

fn walkChildDir(
    b: *index.Builder,
    root_fd: posix.fd_t,
    dir_name: []const u8,
    buf: []align(8) u8,
    depth_limit: u16,
    opts: Options,
) !void {
    assert(buf.len == buffer_len);
    assert(depth_limit >= 1 and depth_limit < max_scan_depth);
    const child_fd = sys.openat(root_fd, dir_name, .dir) catch return;
    defer sys.close(child_fd);

    const first = b.count();
    try listing.drain(b, child_fd, index.no_parent, buf, opts);
    const last = b.count();
    if (first == last) return;

    try walkFromFrames(b, child_fd, first, last, buf, depth_limit, opts);
}

fn keep(name: []const u8, is_dir: bool, opts: Options) bool {
    if (name.len == 0) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (opts.skip_hidden and name[0] == '.') return false;
    if (is_dir and isPruned(name)) return false;
    return true;
}

const listing = switch (builtin.os.tag) {
    .linux => Linux,
    .macos => Darwin,
    else => @compileError("nanospot-core scans macOS and Linux only"),
};

const Linux = struct {
    const linux = std.os.linux;
    const DT_UNKNOWN = 0;
    const DT_DIR = 4;

    fn drain(
        b: *index.Builder,
        fd: posix.fd_t,
        parent: u32,
        buf: []align(8) u8,
        opts: Options,
    ) !void {
        assert(fd != -1);
        assert(buf.len >= 20);
        for (0..max_batches_per_dir) |_| {
            const rc = linux.getdents64(fd, buf.ptr, @intCast(buf.len));
            // An unreadable directory (permissions, raced away) is skipped,
            // not fatal: a home folder always has a few.
            if (posix.errno(rc) != .SUCCESS) return;
            if (rc == 0 or rc > buf.len) return;
            var off: usize = 0;
            while (off < rc) {
                const rem = rc - off;
                if (rem < 20) break;
                const rec = buf[off..rc];
                const reclen = std.mem.readInt(u16, rec[16..18], .little);
                if (reclen < 20 or reclen > rem) break;
                const dtype = rec[18];
                const name = std.mem.sliceTo(rec[19..reclen], 0);
                off += reclen;

                var flags: index.Flags = .{ .dir = dtype == DT_DIR };
                if (dtype == DT_UNKNOWN) flags = statFlags(fd, name);
                if (!keep(name, flags.dir, opts)) continue;
                _ = try b.addScanned(parent, name, flags);
            }
        }
    }

    /// For filesystems that leave `d_type` blank. Opening as a directory
    /// with NOFOLLOW answers "is this a real directory" in one syscall; a
    /// symlink to a directory fails it, which is the answer the walk wants.
    fn statFlags(fd: posix.fd_t, name: []const u8) index.Flags {
        const probe = sys.openat(fd, name, .dir) catch return .{};
        sys.close(probe);
        return .{ .dir = true };
    }
};

const Darwin = struct {
    const attrlist = extern struct {
        bitmapcount: u16,
        reserved: u16,
        commonattr: u32,
        volattr: u32,
        dirattr: u32,
        fileattr: u32,
        forkattr: u32,
    };
    const attribute_set = extern struct {
        commonattr: u32,
        volattr: u32,
        dirattr: u32,
        fileattr: u32,
        forkattr: u32,
    };
    const attrreference = extern struct {
        dataoffset: i32,
        length: u32,
    };

    // <sys/attr.h>
    const ATTR_BIT_MAP_COUNT = 5;
    const ATTR_CMN_NAME: u32 = 0x00000001;
    const ATTR_CMN_OBJTYPE: u32 = 0x00000008;
    const ATTR_CMN_RETURNED_ATTRS: u32 = 0x80000000;
    const FSOPT_PACK_INVAL_ATTRS: u64 = 0x00000008;
    // <sys/vnode.h> enum vtype
    const VDIR = 2;

    extern "c" fn getattrlistbulk(
        dirfd: c_int,
        alist: *const attrlist,
        buf: *anyopaque,
        size: usize,
        options: u64,
    ) c_int;

    const request = attrlist{
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .reserved = 0,
        .commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE,
        .volattr = 0,
        .dirattr = 0,
        .fileattr = 0,
        .forkattr = 0,
    };

    fn drain(
        b: *index.Builder,
        fd: posix.fd_t,
        parent: u32,
        buf: []align(8) u8,
        opts: Options,
    ) !void {
        assert(fd != -1);
        assert(buf.len >= 4 + @sizeOf(attribute_set));
        for (0..max_batches_per_dir) |_| {
            const n = getattrlistbulk(fd, &request, buf.ptr, buf.len, FSOPT_PACK_INVAL_ATTRS);
            if (n <= 0) return;
            var off: usize = 0;
            var left: c_int = n;
            while (left > 0) : (left -= 1) {
                if (buf.len - off < 4) break;
                const tail = buf[off..];
                const len = std.mem.readInt(u32, tail[0..4], .little);
                if (len < 4 + @sizeOf(attribute_set) or len > tail.len) break;
                const rec = tail[0..len];
                off += len;

                // Layout in bit order after the length: the returned set,
                // then the name reference, then the object type.
                var at: usize = 4;
                const returned = std.mem.bytesToValue(
                    attribute_set,
                    rec[at..][0..@sizeOf(attribute_set)],
                );
                at += @sizeOf(attribute_set);
                if (returned.commonattr & ATTR_CMN_NAME == 0) continue;
                if (rec.len - at < @sizeOf(attrreference)) continue;
                const ref = std.mem.bytesToValue(
                    attrreference,
                    rec[at..][0..@sizeOf(attrreference)],
                );
                const name_pos = @as(i64, @intCast(at)) + ref.dataoffset;
                if (name_pos < 0) continue;
                const name_at: usize = @intCast(name_pos);
                if (name_at > rec.len or ref.length > rec.len - name_at) continue;
                at += @sizeOf(attrreference);
                const raw = rec[name_at..][0..ref.length];
                const name = std.mem.sliceTo(raw, 0);

                var objtype: u32 = 0;
                if (returned.commonattr & ATTR_CMN_OBJTYPE != 0) {
                    if (rec.len - at < 4) continue;
                    objtype = std.mem.readInt(u32, rec[at..][0..4], .little);
                }
                const flags: index.Flags = .{ .dir = objtype == VDIR };
                if (!keep(name, flags.dir, opts)) continue;
                _ = try b.addScanned(parent, name, flags);
            }
        }
    }
};

const t = std.testing;

test "walks, prunes, and skips hidden" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "docs/tax");
    try tmp.dir.createDirPath(t.io, "node_modules/left-pad");
    try tmp.dir.createDirPath(t.io, ".git/objects");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "docs/tax/2025.pdf", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "docs/.secret", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "readme.md", .data = "" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];

    var b = index.Builder.init(t.allocator);
    defer b.deinit();
    try scan(&b, root, .{});

    var found = std.StringHashMap(void).init(t.allocator);
    defer {
        var it = found.keyIterator();
        while (it.next()) |k| t.allocator.free(k.*);
        found.deinit();
    }
    var buf: [512]u8 = undefined;
    var id: u32 = 0;
    while (id < b.count()) : (id += 1) {
        const p = b.view().relativePath(id, &buf).?;
        try found.put(try t.allocator.dupe(u8, p), {});
    }
    try t.expect(found.contains("docs/tax/2025.pdf"));
    try t.expect(found.contains("readme.md"));
    try t.expect(found.contains("docs/tax"));
    try t.expect(!found.contains("docs/.secret"));
    try t.expect(!found.contains("node_modules"));
    try t.expect(!found.contains(".git"));
    try t.expectEqual(@as(u32, 4), b.count());
}

test "parallel walk matches single-threaded walk across hidden, pruned, symlink, depth, and unreadable dirs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(t.io, "alpha/nested/deep");
    try tmp.dir.createDirPath(t.io, "beta/sub");
    try tmp.dir.createDirPath(t.io, "gamma/one/two/three");
    try tmp.dir.createDirPath(t.io, "delta");
    try tmp.dir.createDirPath(t.io, "node_modules/pkg");
    try tmp.dir.createDirPath(t.io, ".hidden/inside");
    try tmp.dir.createDirPath(t.io, "unreadable/secret");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "top.txt", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "alpha/a.txt", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "alpha/nested/b.txt", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "alpha/nested/deep/c.txt", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "beta/.dotfile", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "beta/sub/d.txt", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "gamma/one/two/three/leaf.txt", .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unreadable/secret/no.txt", .data = "" });
    // Symlink loop back to parent dir: must be indexed as a plain entry and never walked.
    try tmp.dir.symLink(t.io, "../alpha", "beta/loop", .{ .is_directory = true });

    // Make `unreadable` mode 0o000 (restored in defer so cleanup always succeeds).
    var unreadable_dir = try tmp.dir.openDir(t.io, "unreadable", .{ .iterate = true });
    try unreadable_dir.setPermissions(t.io, .fromMode(0o000));
    defer {
        unreadable_dir.setPermissions(t.io, .fromMode(0o755)) catch {};
        unreadable_dir.close(t.io);
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];

    const depths = [_]u16{ 1, 2, 3, 48 };
    for (depths) |depth| {
        var serial = index.Builder.init(t.allocator);
        defer serial.deinit();
        try scan(&serial, root, .{ .max_depth = depth, .workers = 1 });

        var parallel = index.Builder.init(t.allocator);
        defer parallel.deinit();
        try scan(&parallel, root, .{ .max_depth = depth, .workers = 4 });

        const sv = serial.view();
        const pv = parallel.view();
        try t.expectEqual(sv.count(), pv.count());

        const Entry = struct {
            path: []const u8,
            dir: bool,
            depth: u8,
            path_mask: u32,
            name_mask: u32,

            fn lt(_: void, a: @This(), b: @This()) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        };

        var s_entries = try t.allocator.alloc(Entry, sv.count());
        defer {
            for (s_entries) |e| t.allocator.free(e.path);
            t.allocator.free(s_entries);
        }
        var p_entries = try t.allocator.alloc(Entry, pv.count());
        defer {
            for (p_entries) |e| t.allocator.free(e.path);
            t.allocator.free(p_entries);
        }

        var pbuf: [512]u8 = undefined;
        for (0..sv.count()) |i| {
            const id: u32 = @intCast(i);
            // Verify parent < id invariant on parallel output too.
            const par = pv.parent[id];
            try t.expect(par == index.no_parent or par < id);

            s_entries[i] = .{
                .path = try t.allocator.dupe(u8, sv.relativePath(id, &pbuf).?),
                .dir = sv.flags[id].dir,
                .depth = sv.depth[id],
                .path_mask = sv.path_mask[id],
                .name_mask = sv.name_mask[id],
            };
            p_entries[i] = .{
                .path = try t.allocator.dupe(u8, pv.relativePath(id, &pbuf).?),
                .dir = pv.flags[id].dir,
                .depth = pv.depth[id],
                .path_mask = pv.path_mask[id],
                .name_mask = pv.name_mask[id],
            };
        }

        std.sort.pdq(Entry, s_entries, {}, Entry.lt);
        std.sort.pdq(Entry, p_entries, {}, Entry.lt);
        for (s_entries, p_entries) |se, pe| {
            try t.expectEqualStrings(se.path, pe.path);
            try t.expectEqual(se.dir, pe.dir);
            try t.expectEqual(se.depth, pe.depth);
            try t.expectEqual(se.path_mask, pe.path_mask);
            try t.expectEqual(se.name_mask, pe.name_mask);
        }
    }
}
