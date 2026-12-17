//! The File Index from open to swap: the one place that scans, writes, and
//! replaces the mapped index, so no frontend repeats that sequence.

const std = @import("std");
const index = @import("index.zig");
const live = @import("live.zig");
const scan_mod = @import("scan.zig");
const sys = @import("sys.zig");
const assert = std.debug.assert;

/// The walk a rebuild runs. Tests substitute one that records and interleaves.
pub const Scanner = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (ctx: ?*anyopaque, b: *index.Builder, root: []const u8) anyerror!void = scanRoot,
};

fn scanRoot(_: ?*anyopaque, b: *index.Builder, root: []const u8) anyerror!void {
    return scan_mod.scan(b, root, .{});
}

pub const Outcome = union(enum) { built: u32, failed: anyerror };

/// Called on the rebuilding thread after each scan, once `busy` already
/// reflects whether another scan follows.
pub const Notify = struct {
    ctx: ?*anyopaque = null,
    ready: *const fn (ctx: ?*anyopaque, outcome: Outcome) void,
};

/// Scans `root` and writes the index to `path`; returns the entry count.
pub fn writeIndex(
    gpa: std.mem.Allocator,
    scanner: Scanner,
    root: []const u8,
    path: []const u8,
) !u32 {
    assert(path.len > 0);

    var b = index.Builder.init(gpa);
    defer b.deinit();

    try scanner.run(scanner.ctx, &b, root);
    try b.writeFile(sys.cwd, path);
    const total = b.count();
    assert(total <= index.no_parent);
    return total;
}

/// A read-only mapping of one base index file, shared across `Work`, `Next`,
/// `BaseFile`, and `FileIndex.current` so unchanged generations never re-mmap.
const SharedBase = struct {
    mapped: index.Mapped,
    refs: std.atomic.Value(u32) = .init(1),

    fn create(gpa: std.mem.Allocator, fd: sys.fd_t) !*SharedBase {
        var mapped = try index.Mapped.openFd(fd);
        errdefer mapped.close();
        const sb = try gpa.create(SharedBase);
        sb.* = .{ .mapped = mapped };
        return sb;
    }

    fn retain(sb: *SharedBase) *SharedBase {
        const prev = sb.refs.fetchAdd(1, .monotonic);
        assert(prev > 0);
        assert(prev < std.math.maxInt(u32));
        return sb;
    }

    fn release(sb: *SharedBase, gpa: std.mem.Allocator) void {
        const prev = sb.refs.fetchSub(1, .acq_rel);
        assert(prev > 0);
        if (prev == 1) {
            sb.mapped.close();
            gpa.destroy(sb);
        }
    }
};

/// A generation waiting for the query thread: a retained handle to the base
/// mapping and the delta over it. Dropping a stale generation releases its
/// reference without unmapping pages another holder reads.
const Next = struct {
    base: ?*SharedBase,
    gen: u64,
    live: ?*live.Frozen,

    fn destroy(n: *Next, gpa: std.mem.Allocator) void {
        if (n.base) |b| b.release(gpa);
        if (n.live) |f| f.destroy(gpa);
        gpa.destroy(n);
    }
};

/// A base mapping a full rebuild created, handed to the updater.
const BaseFile = struct {
    base: *SharedBase,
    gen: u64,

    fn destroy(bf: *BaseFile, gpa: std.mem.Allocator) void {
        bf.base.release(gpa);
        gpa.destroy(bf);
    }
};

/// The updater's own generation: a retained base mapping and the delta it
/// applies events to.
const Work = struct {
    base: ?*SharedBase,
    gen: u64,
    delta: live.Delta,

    fn baseView(w: *const Work) ?*const index.View {
        return if (w.base) |b| &b.mapped.view else null;
    }

    fn deinit(w: *Work, gpa: std.mem.Allocator) void {
        if (w.base) |b| b.release(gpa);
        w.delta.deinit();
        w.* = undefined;
    }
};

pub const Updated = enum { unchanged, published };

pub const FileIndex = struct {
    gpa: std.mem.Allocator,
    path: []const u8,
    root: []const u8,
    scanner: Scanner,
    /// Query thread only, like `adopt`. `current` mirrors `current_base.mapped`
    /// while `current_base` owns the reference count.
    current: ?index.Mapped = null,
    current_base: ?*SharedBase = null,
    current_gen: u64 = 0,
    current_live: ?*live.Frozen = null,
    ready: std.atomic.Value(?*Next) = .init(null),
    running: std.atomic.Value(bool) = .init(false),
    requested: std.atomic.Value(u32) = .init(0),
    /// Generations number in the order their content began: a scan takes
    /// its number before it walks, a compaction before it folds.
    next_gen: std.atomic.Value(u64) = .init(0),
    inbox: std.atomic.Value(?*BaseFile) = .init(null),
    /// Updater only.
    work: ?Work = null,
    updating: std.atomic.Mutex = .unlocked,
    compact_after: u32 = live.compact_after,

    /// Maps the last good index at `path` if one is there, and starts empty
    /// otherwise. Removes temp files a crashed build left beside it.
    pub fn open(
        gpa: std.mem.Allocator,
        path: []const u8,
        root: []const u8,
        scanner: Scanner,
    ) !FileIndex {
        assert(path.len > 0);

        const owned_path = try gpa.dupe(u8, path);
        errdefer gpa.free(owned_path);

        const owned_root = try gpa.dupe(u8, root);
        errdefer gpa.free(owned_root);

        removeStaleTemps(gpa, path);
        var fi: FileIndex = .{
            .gpa = gpa,
            .path = owned_path,
            .root = owned_root,
            .scanner = scanner,
        };
        fi.mapExisting();
        assert(owned_path.len == path.len);
        return fi;
    }

    /// The file at `path` becomes generation 0, for queries and the updater.
    fn mapExisting(fi: *FileIndex) void {
        const fd = sys.openat(sys.cwd, fi.path, .read) catch return;
        defer sys.close(fd);
        const sb = SharedBase.create(fi.gpa, fd) catch return;
        fi.current_base = sb;
        fi.current = sb.mapped;
        fi.handBase(sb.retain(), 0);
    }

    pub fn close(fi: *FileIndex) void {
        if (fi.current_base) |b| b.release(fi.gpa);
        if (fi.current_live) |f| f.destroy(fi.gpa);
        if (fi.ready.swap(null, .acq_rel)) |n| n.destroy(fi.gpa);
        if (fi.inbox.swap(null, .acq_rel)) |bf| bf.destroy(fi.gpa);
        if (fi.work) |*w| w.deinit(fi.gpa);
        fi.gpa.free(fi.path);
        fi.gpa.free(fi.root);
        fi.* = undefined;
    }

    /// The current mapped index without its delta; query thread only.
    pub fn view(fi: *const FileIndex) ?index.View {
        return if (fi.current) |m| m.view else null;
    }

    /// The current index with its delta; query thread only. The slices live
    /// until the next `adopt` that returns true.
    pub fn layers(fi: *const FileIndex) ?live.Layers {
        var out: live.Layers = .{};
        if (fi.current) |m| out.base = m.view;
        if (fi.current_live) |f| {
            out.base_dead = f.base_dead;
            out.overlay_dead = f.overlay_dead;
            out.overlay_ghost = f.overlay_ghost;
            if (f.overlay.count() > 0) out.overlay = f.overlay;
        }
        if (out.base == null and out.overlay == null) return null;
        return out;
    }

    /// True while a scan runs or one is queued. Safe from any thread.
    pub fn busy(fi: *const FileIndex) bool {
        return fi.running.load(.seq_cst) or fi.requested.load(.seq_cst) > 0;
    }

    /// Swaps in the newest finished generation and unmaps the old one; true
    /// when the index changed. Call it on the thread that runs queries.
    pub fn adopt(fi: *FileIndex) bool {
        assert(fi.path.len > 0);
        const next = fi.ready.swap(null, .acq_rel) orelse return false;
        // An updater that had not seen a newer scan yet published over it.
        if (next.gen < fi.current_gen) {
            next.destroy(fi.gpa);
            return false;
        }
        if (fi.current_base) |b| b.release(fi.gpa);
        if (fi.current_live) |f| f.destroy(fi.gpa);
        fi.current_base = next.base;
        fi.current = if (next.base) |b| b.mapped else null;
        fi.current_gen = next.gen;
        fi.current_live = next.live;
        fi.gpa.destroy(next);
        assert(fi.current != null or fi.current_live != null);
        return true;
    }

    fn publish(fi: *FileIndex, next: *Next) void {
        assert(next.base != null or next.live != null);
        if (fi.ready.swap(next, .acq_rel)) |stale| stale.destroy(fi.gpa);
    }

    fn handBase(fi: *FileIndex, base: *SharedBase, gen: u64) void {
        const bf = fi.gpa.create(BaseFile) catch {
            base.release(fi.gpa);
            return;
        };
        bf.* = .{ .base = base, .gen = gen };
        if (fi.inbox.swap(bf, .acq_rel)) |stale| stale.destroy(fi.gpa);
    }

    /// Applies changed absolute `paths`, takes any base a rebuild handed
    /// over, compacts past `compact_after`, and publishes for `adopt`. One
    /// updater thread at a time, never the query thread: it reads the disk.
    pub fn update(fi: *FileIndex, paths: []const []const u8) !Updated {
        const locked = fi.updating.tryLock();
        assert(locked);
        defer fi.updating.unlock();

        var changed = false;
        if (fi.inbox.swap(null, .acq_rel)) |bf| changed = try fi.takeBase(bf);
        if (fi.work == null) {
            fi.work = .{ .base = null, .gen = 0, .delta = try .init(fi.gpa, fi.root) };
        }
        const w = &fi.work.?;
        const before = w.delta.edits;
        for (paths) |p| {
            const rel = fi.relative(w, p) orelse continue;
            try w.delta.apply(w.baseView(), rel);
        }
        changed = changed or w.delta.edits != before;
        // A scan in flight will replace the base; folding now would race it.
        if (w.delta.size() > fi.compact_after and !fi.busy()) {
            try fi.compact();
            changed = true;
        }
        if (!changed) return .unchanged;
        try fi.publishWork();
        return .published;
    }

    fn relative(fi: *const FileIndex, w: *const Work, abs: []const u8) ?[]const u8 {
        const root = w.delta.root();
        // The index file and its temps change on every write of the index.
        if (std.mem.startsWith(u8, abs, fi.path)) return null;
        if (abs.len <= root.len + 1 or !std.mem.startsWith(u8, abs, root)) return null;
        if (abs[root.len] != '/') return null;
        const rel = std.mem.trimEnd(u8, abs[root.len + 1 ..], "/");
        return if (rel.len == 0) null else rel;
    }

    /// True when `bf` became the updater's base. Paths the old delta changed
    /// are probed again on it, since the scan may have passed them before
    /// they changed.
    fn takeBase(fi: *FileIndex, bf: *BaseFile) !bool {
        if (fi.work) |*w| {
            if (w.base != null and bf.gen <= w.gen) {
                bf.destroy(fi.gpa);
                return false;
            }
        }
        var next: Work = .{
            .base = bf.base,
            .gen = bf.gen,
            .delta = live.Delta.init(fi.gpa, bf.base.mapped.view.root) catch |e| {
                bf.destroy(fi.gpa);
                return e;
            },
        };
        fi.gpa.destroy(bf);
        errdefer next.deinit(fi.gpa);

        if (fi.work) |*old| {
            for (old.delta.journal.keys()) |rel| try next.delta.apply(next.baseView(), rel);
            old.deinit(fi.gpa);
        }
        fi.work = next;
        return true;
    }

    fn compact(fi: *FileIndex) !void {
        const w = &fi.work.?;
        const gen = fi.next_gen.fetchAdd(1, .seq_cst) + 1;
        var merged = try live.compact(fi.gpa, w.baseView(), &w.delta);
        defer merged.deinit();

        const fd = try merged.writeFileOpen(sys.cwd, fi.path);
        const base = blk: {
            defer sys.close(fd);
            break :blk try SharedBase.create(fi.gpa, fd);
        };
        errdefer base.release(fi.gpa);

        const delta = try live.Delta.init(fi.gpa, base.mapped.view.root);
        w.deinit(fi.gpa);
        w.* = .{ .base = base, .gen = gen, .delta = delta };
        assert(w.delta.size() == 0);
    }

    fn publishWork(fi: *FileIndex) !void {
        const w = &fi.work.?;
        const next = try fi.gpa.create(Next);
        errdefer fi.gpa.destroy(next);

        const frozen: ?*live.Frozen = if (w.delta.size() > 0) try w.delta.freeze(fi.gpa) else null;
        errdefer if (frozen) |f| f.destroy(fi.gpa);

        const base: ?*SharedBase = if (w.base) |b| b.retain() else null;
        next.* = .{ .base = base, .gen = w.gen, .live = frozen };
        if (base == null and frozen == null) {
            fi.gpa.destroy(next);
            return;
        }
        fi.publish(next);
    }

    /// Blocks the calling thread for a scan that begins after this call.
    /// When a scan is already running, it returns at once and the running
    /// caller scans once more, so a burst of requests costs one extra scan.
    pub fn rebuild(fi: *FileIndex, notify: Notify) void {
        assert(fi.path.len > 0);
        _ = fi.requested.fetchAdd(1, .seq_cst);
        while (fi.running.cmpxchgStrong(false, true, .seq_cst, .seq_cst) == null) {
            _ = fi.requested.swap(0, .seq_cst);
            const outcome = fi.buildOnce();
            fi.running.store(false, .seq_cst);
            notify.ready(notify.ctx, outcome);
            if (fi.requested.load(.seq_cst) == 0) return;
        }
    }

    fn buildOnce(fi: *FileIndex) Outcome {
        const gen = fi.next_gen.fetchAdd(1, .seq_cst) + 1;
        const next = fi.gpa.create(Next) catch |e| return .{ .failed = e };
        const fd = fi.buildFile() catch |e| {
            fi.gpa.destroy(next);
            return .{ .failed = e };
        };
        const base = blk: {
            defer sys.close(fd);
            break :blk SharedBase.create(fi.gpa, fd) catch |e| {
                fi.gpa.destroy(next);
                return .{ .failed = e };
            };
        };
        const count = base.mapped.view.count();
        const for_updater = base.retain();
        next.* = .{ .base = base, .gen = gen, .live = null };
        fi.publish(next);
        fi.handBase(for_updater, gen);
        return .{ .built = count };
    }

    fn buildFile(fi: *FileIndex) !sys.fd_t {
        var b = index.Builder.init(fi.gpa);
        defer b.deinit();

        try fi.scanner.run(fi.scanner.ctx, &b, fi.root);
        assert(b.count() <= index.no_parent);
        return b.writeFileOpen(sys.cwd, fi.path);
    }
};

fn removeStaleTemps(gpa: std.mem.Allocator, path: []const u8) void {
    const dir = std.fs.path.dirname(path) orelse ".";
    const base = std.fs.path.basename(path);

    var listing = index.Builder.init(gpa);
    defer listing.deinit();

    scan_mod.scan(&listing, dir, .{ .skip_hidden = false, .max_depth = 1 }) catch return;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    for (0..listing.count()) |i| {
        const name = listing.name(@intCast(i));
        if (!isTempOf(name, base)) continue;
        const stale = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch continue;
        sys.unlinkat(sys.cwd, stale);
    }
}

fn isTempOf(name: []const u8, base: []const u8) bool {
    return name.len > base.len and std.mem.startsWith(u8, name, base) and
        name[base.len] == '.' and std.mem.endsWith(u8, name, ".tmp");
}

const t = std.testing;

const Probe = struct {
    fi: *FileIndex = undefined,
    scans: u32 = 0,
    requests_during_first_scan: u32 = 0,
    request_during_scans: u32 = 0,
    fail_on_scan: ?u32 = null,
    busy_while_scanning: bool = true,
    outcomes: std.ArrayList(Outcome) = .empty,
    busy_at_notify: std.ArrayList(bool) = .empty,

    fn scanner(p: *Probe) Scanner {
        return .{ .ctx = p, .run = run };
    }

    fn notify(p: *Probe) Notify {
        return .{ .ctx = p, .ready = ready };
    }

    fn run(ctx: ?*anyopaque, b: *index.Builder, root: []const u8) anyerror!void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.scans += 1;
        p.busy_while_scanning = p.busy_while_scanning and p.fi.busy();
        if (p.fail_on_scan == p.scans) return error.AccessDenied;
        if (p.scans == 1) {
            for (0..p.requests_during_first_scan) |_| p.fi.rebuild(p.notify());
        }
        if (p.scans <= p.request_during_scans) p.fi.rebuild(p.notify());
        try b.setRoot(root);
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "scan-{d}", .{p.scans});
        _ = try b.add(index.no_parent, name, .{});
    }

    fn ready(ctx: ?*anyopaque, outcome: Outcome) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.outcomes.append(t.allocator, outcome) catch unreachable;
        p.busy_at_notify.append(t.allocator, p.fi.busy()) catch unreachable;
    }

    fn deinit(p: *Probe) void {
        p.outcomes.deinit(t.allocator);
        p.busy_at_notify.deinit(t.allocator);
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.posix.PATH_MAX]u8 = undefined,
    path_buf: [std.posix.PATH_MAX]u8 = undefined,
    root: []const u8 = "",
    path: []const u8 = "",

    fn init(f: *Fixture) !void {
        f.tmp = t.tmpDir(.{});
        f.root = f.root_buf[0..try f.tmp.dir.realPath(t.io, &f.root_buf)];
        f.path = try std.fmt.bufPrint(&f.path_buf, "{s}/names.flix", .{f.root});
    }

    fn exists(f: *Fixture, name: []const u8) bool {
        f.tmp.dir.access(t.io, name, .{}) catch return false;
        return true;
    }

    fn firstName(fi: *const FileIndex) []const u8 {
        const v = fi.view().?;
        return v.name(0);
    }
};

test "a rebuild asked for during a scan runs one follow-up scan" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{ .requests_during_first_scan = 2 };
    defer probe.deinit();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    probe.fi = &fi;

    fi.rebuild(probe.notify());

    try t.expectEqual(@as(u32, 2), probe.scans);
    try t.expectEqual(@as(usize, 2), probe.outcomes.items.len);
    try t.expect(fi.adopt());
    try t.expectEqualStrings("scan-2", Fixture.firstName(&fi));
    try t.expect(!fi.adopt());
}

test "a request during every scan of a long burst still gets its scan" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{ .request_during_scans = 100 };
    defer probe.deinit();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    probe.fi = &fi;

    fi.rebuild(probe.notify());

    try t.expectEqual(@as(u32, 101), probe.scans);
    try t.expect(!fi.busy());
    try t.expect(fi.adopt());
    try t.expectEqualStrings("scan-101", Fixture.firstName(&fi));
}

test "rebuilds from many threads at once leave one valid index" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    try f.tmp.dir.createDirPath(t.io, "Music/Albums");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "Music/Albums/kind-of-blue.flac", .data = "" });
    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();

    const Tally = struct {
        failures: std.atomic.Value(u32) = .init(0),
        fn ready(ctx: ?*anyopaque, outcome: Outcome) void {
            const tally: *@This() = @ptrCast(@alignCast(ctx));
            if (outcome == .failed) _ = tally.failures.fetchAdd(1, .monotonic);
        }
    };
    var tally: Tally = .{};
    var threads: [8]std.Thread = undefined;
    const notify: Notify = .{ .ctx = &tally, .ready = Tally.ready };
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, FileIndex.rebuild, .{ &fi, notify });
    }
    for (threads) |th| th.join();

    try t.expectEqual(@as(u32, 0), tally.failures.load(.monotonic));
    try t.expect(!fi.busy());
    try t.expect(fi.adopt());
    try t.expectEqual(@as(u32, 4), fi.view().?.count());
}

test "busy holds from the request until the last scan lands" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{ .requests_during_first_scan = 1 };
    defer probe.deinit();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    probe.fi = &fi;

    try t.expect(!fi.busy());
    fi.rebuild(probe.notify());

    try t.expect(probe.busy_while_scanning);
    try t.expectEqualSlices(bool, &.{ true, false }, probe.busy_at_notify.items);
    try t.expect(!fi.busy());
}

test "a failed scan keeps the last good index" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{ .fail_on_scan = 2 };
    defer probe.deinit();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    probe.fi = &fi;

    fi.rebuild(probe.notify());
    try t.expect(fi.adopt());
    fi.rebuild(probe.notify());

    try t.expectEqual(error.AccessDenied, probe.outcomes.items[1].failed);
    try t.expect(!fi.adopt());
    try t.expectEqualStrings("scan-1", Fixture.firstName(&fi));
    try t.expect(!fi.busy());
}

test "opens the last good index before any rebuild" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{};
    defer probe.deinit();
    {
        var first = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
        defer first.close();
        probe.fi = &first;
        first.rebuild(probe.notify());
    }
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    try t.expectEqualStrings("scan-1", Fixture.firstName(&fi));
}

test "opens empty over a missing or corrupt index" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var missing = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer missing.close();
    try t.expect(missing.view() == null);

    try f.tmp.dir.writeFile(t.io, .{
        .sub_path = "names.flix",
        .data = "FLIX" ++ @as([200]u8, @splat(0)),
    });
    var corrupt = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer corrupt.close();
    try t.expect(corrupt.view() == null);
}

fn topPath(fi: *const FileIndex, q: []const u8, buf: []u8) ?[]const u8 {
    const l = fi.layers() orelse return null;
    var hits: [8]@import("search.zig").Hit = undefined;
    const n = l.search(q, &hits);
    if (n == 0) return null;
    return l.relativePath(hits[0].id, buf);
}

fn absPath(f: *Fixture, buf: []u8, rel: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ f.root, rel }) catch unreachable;
}

test "a file created after the scan is found once the update is adopted" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    try f.tmp.dir.createDirPath(t.io, "Documents");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "Documents/old.txt", .data = "" });
    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();
    fi.rebuild(.{ .ready = struct {
        fn ready(_: ?*anyopaque, _: Outcome) void {}
    }.ready });
    try t.expect(fi.adopt());
    var buf: [256]u8 = undefined;
    try t.expect(topPath(&fi, "fresh", &buf) == null);

    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "Documents/fresh-notes.md", .data = "" });
    var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
    try t.expectEqual(Updated.published, try fi.update(&.{absPath(&f, &abs_buf, "Documents/fresh-notes.md")}));
    try t.expect(topPath(&fi, "fresh", &buf) == null);
    try t.expect(fi.adopt());

    try t.expectEqualStrings("Documents/fresh-notes.md", topPath(&fi, "fresh", &buf).?);
    try t.expectEqual(Updated.unchanged, try fi.update(&.{absPath(&f, &abs_buf, "Documents/old.txt")}));
}

test "an update with no index on disk starts from an empty base" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();
    try t.expect(fi.layers() == null);

    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "first.txt", .data = "" });
    var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
    try t.expectEqual(Updated.published, try fi.update(&.{absPath(&f, &abs_buf, "first.txt")}));
    try t.expect(fi.adopt());
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("first.txt", topPath(&fi, "first", &buf).?);
}

test "compaction past the limit rewrites the mapped file with the changes" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "doomed.txt", .data = "" });
    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();
    fi.compact_after = 2;
    fi.rebuild(.{ .ready = struct {
        fn ready(_: ?*anyopaque, _: Outcome) void {}
    }.ready });
    try t.expect(fi.adopt());
    try t.expectEqual(@as(u32, 1), fi.view().?.count());

    var bufs: [3][std.posix.PATH_MAX]u8 = undefined;
    for ([_][]const u8{ "one.txt", "two.txt" }) |p| try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "" });
    try f.tmp.dir.deleteFile(t.io, "doomed.txt");
    _ = try fi.update(&.{
        absPath(&f, &bufs[0], "one.txt"),
        absPath(&f, &bufs[1], "two.txt"),
        absPath(&f, &bufs[2], "doomed.txt"),
    });
    try t.expect(fi.adopt());

    try t.expectEqual(@as(u32, 2), fi.view().?.count());
    try t.expect(fi.current_live == null);
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("two.txt", topPath(&fi, "two", &buf).?);

    var reopened = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer reopened.close();
    try t.expectEqual(@as(u32, 2), reopened.view().?.count());
    try t.expect(topPath(&reopened, "doomed", &buf) == null);
}

test "a rebuild hands its base to the updater, which replays what changed" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{};
    defer probe.deinit();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    probe.fi = &fi;

    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "late.txt", .data = "" });
    var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
    _ = try fi.update(&.{absPath(&f, &abs_buf, "late.txt")});
    // The probe's scan never lists late.txt, like a walk that passed its
    // folder before the file appeared.
    fi.rebuild(probe.notify());
    try t.expect(fi.adopt());
    var buf: [256]u8 = undefined;
    try t.expect(topPath(&fi, "late", &buf) == null);

    try t.expectEqual(Updated.published, try fi.update(&.{}));
    try t.expect(fi.adopt());
    try t.expectEqualStrings("late.txt", topPath(&fi, "late", &buf).?);
    try t.expectEqualStrings("scan-1", topPath(&fi, "scan", &buf).?);
}

test "adopt drops a generation older than the one it holds" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    var probe: Probe = .{};
    defer probe.deinit();
    var fi = try FileIndex.open(t.allocator, f.path, f.root, probe.scanner());
    defer fi.close();
    probe.fi = &fi;

    fi.rebuild(probe.notify());
    _ = try fi.update(&.{});
    try t.expect(fi.adopt());
    fi.rebuild(probe.notify());
    try t.expect(fi.adopt());
    try t.expectEqualStrings("scan-2", Fixture.firstName(&fi));

    // The updater still holds scan-1 and publishes before it sees scan-2.
    try fi.publishWork();
    try t.expect(!fi.adopt());
    try t.expectEqualStrings("scan-2", Fixture.firstName(&fi));
}

test "open removes the temp files a crashed build left" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "names.flix.tmp", .data = "" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "names.flix.4242.7.tmp", .data = "" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "other.tmp", .data = "" });

    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();

    try t.expect(!f.exists("names.flix.tmp"));
    try t.expect(!f.exists("names.flix.4242.7.tmp"));
    try t.expect(f.exists("other.tmp"));
}

test "repeated updates over an unchanged base reuse one SharedBase mapping and refcount cleanly" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    try f.tmp.dir.createDirPath(t.io, "docs");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "docs/seed.txt", .data = "" });

    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();

    const opens_before_build = index.test_open_fd_calls.load(.monotonic);
    fi.rebuild(.{ .ready = struct {
        fn ready(_: ?*anyopaque, _: Outcome) void {}
    }.ready });
    try t.expect(fi.adopt());
    // buildOnce maps the new base file exactly once (not twice).
    try t.expectEqual(opens_before_build + 1, index.test_open_fd_calls.load(.monotonic));

    const base_ptr = fi.current_base.?;
    const map_ptr = fi.current.?.bytes.ptr;
    try t.expectEqual(@as(u32, 2), base_ptr.refs.load(.monotonic));

    var rel_buf: [64]u8 = undefined;
    var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
    const opens_before_updates = index.test_open_fd_calls.load(.monotonic);
    for (0..16) |i| {
        const rel = try std.fmt.bufPrint(&rel_buf, "docs/file-{d}.txt", .{i});
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = "" });
        try t.expectEqual(Updated.published, try fi.update(&.{absPath(&f, &abs_buf, rel)}));
        // Pending Next + current_base + work.base = 3 references.
        try t.expectEqual(@as(u32, 3), base_ptr.refs.load(.monotonic));
        try t.expect(fi.adopt());
        try t.expectEqual(base_ptr, fi.current_base.?);
        try t.expectEqual(map_ptr, fi.current.?.bytes.ptr);
        try t.expectEqual(@as(u32, 2), base_ptr.refs.load(.monotonic));
    }
    try t.expectEqual(opens_before_updates, index.test_open_fd_calls.load(.monotonic));
}

test "4096 incremental updates over an unchanged base perform zero redundant mmaps" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init();
    defer f.tmp.cleanup();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "seed.txt", .data = "" });

    var fi = try FileIndex.open(t.allocator, f.path, f.root, .{});
    defer fi.close();
    fi.rebuild(.{ .ready = struct {
        fn ready(_: ?*anyopaque, _: Outcome) void {}
    }.ready });
    try t.expect(fi.adopt());
    // Take the rebuilt base into Work before measuring incremental updates.
    try t.expectEqual(Updated.published, try fi.update(&.{}));
    try t.expect(fi.adopt());

    const base_ptr = fi.current_base.?;
    const opens_before = index.test_open_fd_calls.load(.monotonic);
    var rel_buf: [64]u8 = undefined;
    var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
    for (0..live.compact_after) |i| {
        const rel = try std.fmt.bufPrint(&rel_buf, "inc-{d}.txt", .{i});
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = rel, .data = "" });
        try t.expectEqual(Updated.published, try fi.update(&.{absPath(&f, &abs_buf, rel)}));
        try t.expect(fi.adopt());
        try t.expectEqual(base_ptr, fi.current_base.?);
    }
    try t.expectEqual(opens_before, index.test_open_fd_calls.load(.monotonic));
    try t.expectEqual(@as(u32, live.compact_after), fi.current_live.?.overlay.count());
}
