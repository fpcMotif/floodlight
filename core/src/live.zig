//! The File Index between compactions. Paths that changed on disk go into a
//! small heap overlay of new entries and a tombstone list over the mapped
//! table. Search reads both through `Layers`, and `compact` folds them into
//! the next mapped file.
//!
//! The overlay is a table of its own, so search runs on it unchanged. An
//! entry added under a folder the mapped table already has gets copies of
//! that folder's chain as ghosts: entries that carry the path and never come
//! back as hits.

const std = @import("std");
const index = @import("index.zig");
const scan_mod = @import("scan.zig");
const search_mod = @import("search.zig");
const sys = @import("sys.zig");
const assert = std.debug.assert;

const no_parent = index.no_parent;

/// Hit ids with this bit set name an overlay entry.
pub const overlay_tag: u32 = 1 << 31;
/// Overlay entries plus tombstones past which the updater compacts. PR #128
/// used the same bound: a 4096-entry overlay searches in microseconds.
pub const compact_after: u32 = 4096;
/// What the overlay leaves out, kept equal to what the full scan leaves out.
const scan_opts: scan_mod.Options = .{};

/// What one query reads: the mapped table and a frozen delta over it. Plain
/// slices, copied by value; the owner keeps both alive while a copy is used.
pub const Layers = struct {
    base: ?index.View = null,
    base_dead: []const u32 = &.{},
    overlay: ?index.View = null,
    overlay_dead: []const u32 = &.{},
    overlay_ghost: []const u32 = &.{},

    /// Allocates nothing, like `search.search`.
    pub fn search(l: *const Layers, text: []const u8, out: []search_mod.Hit) usize {
        var layers: [2]search_mod.Layer = undefined;
        var n: usize = 0;
        if (l.base) |*b| {
            assert(b.count() < overlay_tag);
            layers[n] = .{ .view = b, .scope = .{ .dead = l.base_dead } };
            n += 1;
        }
        if (l.overlay) |*o| {
            assert(o.count() < overlay_tag);
            layers[n] = .{ .view = o, .scope = .{
                .dead = l.overlay_dead,
                .ghost = l.overlay_ghost,
                .tag = overlay_tag,
            } };
            n += 1;
        }
        assert(n <= layers.len);
        return search_mod.searchLayers(layers[0..n], text, out);
    }

    pub fn root(l: *const Layers) []const u8 {
        if (l.base) |b| return b.root;
        if (l.overlay) |o| return o.root;
        return "";
    }

    /// Entries a query can reach. Entries under a tombstoned folder still
    /// count, so this is an upper bound once anything is deleted.
    pub fn count(l: *const Layers) u32 {
        const base: u32 = if (l.base) |b| b.count() else 0;
        const overlay: u32 = if (l.overlay) |o| o.count() else 0;
        const dead: u32 = @intCast(@min(base, l.base_dead.len));
        const ghosts: u32 = @intCast(@min(overlay, l.overlay_ghost.len));
        return (base - dead) + (overlay - ghosts);
    }

    pub fn relativePath(l: *const Layers, id: u32, buf: []u8) ?[]const u8 {
        const at = l.locate(id) orelse return null;
        return at.view.relativePath(at.id, buf);
    }

    pub fn isDir(l: *const Layers, id: u32) bool {
        const at = l.locate(id) orelse return false;
        if (at.id >= at.view.flags.len) return false;
        return at.view.flags[at.id].dir;
    }

    const At = struct { view: *const index.View, id: u32 };

    fn locate(l: *const Layers, id: u32) ?At {
        if (id & overlay_tag != 0) {
            if (l.overlay) |*o| return .{ .view = o, .id = id & ~overlay_tag };
            return null;
        }
        if (l.base) |*b| return .{ .view = b, .id = id };
        return null;
    }
};

/// A `Delta` copied for readers. Immutable; whoever adopts it frees it once
/// no query holds its slices.
pub const Frozen = struct {
    arena: std.heap.ArenaAllocator,
    overlay: index.View,
    base_dead: []const u32,
    overlay_dead: []const u32,
    overlay_ghost: []const u32,

    pub fn destroy(f: *Frozen, gpa: std.mem.Allocator) void {
        var arena = f.arena;
        gpa.destroy(f);
        arena.deinit();
    }
};

const Span = struct { lo: u32, hi: u32 };

/// The updater's mutable changes over one base. Single-threaded: only the
/// updater touches it, and readers see `freeze` copies.
pub const Delta = struct {
    gpa: std.mem.Allocator,
    /// Owns every path string below: lookup keys and the journal.
    strings: std.heap.ArenaAllocator,
    overlay: index.Builder,
    /// Sorted. Hides an overlay entry and everything under it.
    overlay_dead: std.ArrayList(u32) = .empty,
    /// Sorted. Overlay folders standing in for a base folder.
    overlay_ghost: std.ArrayList(u32) = .empty,
    /// The base id behind each ghost, keyed by overlay id.
    ghost_base: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Sorted. Base ids deleted on disk, each hiding its subtree.
    base_dead: std.ArrayList(u32) = .empty,
    /// Root-relative path to the newest overlay entry at that path.
    by_path: std.StringHashMapUnmanaged(u32) = .empty,
    /// Root-relative folder path to its base id.
    base_dirs: std.StringHashMapUnmanaged(u32) = .empty,
    /// Per base folder (`no_parent` for the root), the id span holding its
    /// children. One pass over the parent column finds it, so later lookups
    /// in that folder scan only the span.
    child_spans: std.AutoHashMapUnmanaged(u32, Span) = .empty,
    /// Paths whose change readers saw, in order, for replay onto a new base.
    journal: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Bumped on every change a reader would see.
    edits: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, root_path: []const u8) !Delta {
        var d: Delta = .{
            .gpa = gpa,
            .strings = .init(gpa),
            .overlay = .init(gpa),
        };
        errdefer d.deinit();
        try d.overlay.setRoot(root_path);
        assert(d.overlay.count() == 0);
        return d;
    }

    pub fn deinit(d: *Delta) void {
        d.overlay_dead.deinit(d.gpa);
        d.overlay_ghost.deinit(d.gpa);
        d.ghost_base.deinit(d.gpa);
        d.base_dead.deinit(d.gpa);
        d.by_path.deinit(d.gpa);
        d.base_dirs.deinit(d.gpa);
        d.child_spans.deinit(d.gpa);
        d.journal.deinit(d.gpa);
        d.overlay.deinit();
        d.strings.deinit();
        d.* = undefined;
    }

    pub fn root(d: *const Delta) []const u8 {
        return d.overlay.root.items;
    }

    /// Overlay entries plus tombstones: what compaction is triggered on.
    pub fn size(d: *const Delta) u32 {
        return d.overlay.count() + @as(u32, @intCast(d.base_dead.items.len));
    }

    pub fn freeze(d: *const Delta, gpa: std.mem.Allocator) !*Frozen {
        const f = try gpa.create(Frozen);
        errdefer gpa.destroy(f);
        f.arena = .init(gpa);
        errdefer f.arena.deinit();

        const a = f.arena.allocator();
        const v = d.overlay.view();
        f.overlay = .{
            .path_mask = try a.dupe(u32, v.path_mask),
            .name_mask = try a.dupe(u32, v.name_mask),
            .parent = try a.dupe(u32, v.parent),
            .name_off = try a.dupe(u32, v.name_off),
            .name_len = try a.dupe(u16, v.name_len),
            .flags = try a.dupe(index.Flags, v.flags),
            .depth = try a.dupe(u8, v.depth),
            .names = try a.dupe(u8, v.names),
            .root = try a.dupe(u8, v.root),
        };
        f.base_dead = try a.dupe(u32, d.base_dead.items);
        f.overlay_dead = try a.dupe(u32, d.overlay_dead.items);
        f.overlay_ghost = try a.dupe(u32, d.overlay_ghost.items);
        assert(f.overlay.count() == d.overlay.count());
        return f;
    }

    /// Brings `rel` (root-relative) in line with the disk: one probe says
    /// whether it is a folder, a file, or gone, whatever the event claimed.
    pub fn apply(d: *Delta, base: ?*const index.View, rel: []const u8) !void {
        if (!indexable(rel)) return;
        var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
        const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ d.root(), rel }) catch return;
        var kind = sys.probe(abs);
        if (kind == .dir and !scan_mod.keep(std.fs.path.basename(rel), true, scan_opts)) kind = .missing;

        const before = d.edits;
        switch (kind) {
            .missing => try d.remove(base, rel),
            .file, .dir => try d.ensure(base, rel, kind == .dir),
        }
        if (d.edits != before) {
            const gop = try d.journal.getOrPut(d.gpa, rel);
            if (!gop.found_existing) gop.key_ptr.* = try d.dupe(rel);
        }
    }

    fn ensure(d: *Delta, base: ?*const index.View, rel: []const u8, is_dir: bool) !void {
        if (d.findOverlay(rel)) |oid| {
            if (!d.isGhost(oid)) {
                if (d.overlay.isDir(oid) == is_dir) return;
                try d.killOverlay(oid);
            }
        }
        if (base) |b| {
            if (try d.findBase(b, rel)) |bid| {
                if (b.flags[bid].dir == is_dir) return;
                try d.killBase(bid);
                if (d.findOverlay(rel)) |ghost| try d.killOverlay(ghost);
            }
        }
        const parent = try d.ensureDir(base, dirname(rel));
        // A new folder above `rel` was listed whole, `rel` included.
        if (d.findOverlay(rel)) |oid| {
            if (!d.isGhost(oid) and d.overlay.isDir(oid) == is_dir) return;
        }
        const id = try d.overlay.add(parent, std.fs.path.basename(rel), .{ .dir = is_dir });
        try d.putPath(rel, id);
        d.edits += 1;
        if (is_dir) try d.graft(rel, id);
    }

    fn remove(d: *Delta, base: ?*const index.View, rel: []const u8) !void {
        if (d.findOverlay(rel)) |oid| try d.killOverlay(oid);
        if (base) |b| {
            if (try d.findBase(b, rel)) |bid| try d.killBase(bid);
        }
    }

    /// The overlay id of folder `rel_dir`, adding it and the folders above it
    /// as needed; `no_parent` for the root.
    fn ensureDir(d: *Delta, base: ?*const index.View, rel_dir: []const u8) !u32 {
        if (rel_dir.len == 0) return no_parent;
        var parent: u32 = no_parent;
        var it = std.mem.splitScalar(u8, rel_dir, '/');
        while (it.next()) |comp| {
            const end = @intFromPtr(comp.ptr) - @intFromPtr(rel_dir.ptr) + comp.len;
            assert(end <= rel_dir.len);
            const prefix = rel_dir[0..end];
            if (d.findOverlay(prefix)) |oid| {
                if (d.isGhost(oid) or d.overlay.isDir(oid)) {
                    parent = oid;
                    continue;
                }
                try d.killOverlay(oid);
            }
            var base_dir: ?u32 = null;
            if (base) |b| {
                if (try d.findBase(b, prefix)) |bid| {
                    if (b.flags[bid].dir) base_dir = bid else try d.killBase(bid);
                }
            }
            const id = try d.overlay.add(parent, comp, .{ .dir = true });
            try d.putPath(prefix, id);
            if (base_dir) |bid| {
                _ = try insertSorted(d.gpa, &d.overlay_ghost, id);
                try d.ghost_base.put(d.gpa, id, bid);
            } else {
                d.edits += 1;
                try d.graft(prefix, id);
            }
            parent = id;
        }
        assert(parent != no_parent);
        return parent;
    }

    /// Lists a folder new to the index into the overlay under `dir_id`. A
    /// moved-in folder raises one event, not one per entry inside it.
    fn graft(d: *Delta, rel_dir: []const u8, dir_id: u32) !void {
        const depth = std.mem.count(u8, rel_dir, "/") + 1;
        if (depth >= scan_opts.max_depth) return;
        var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
        const abs = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ d.root(), rel_dir }) catch return;

        var listing = index.Builder.init(d.gpa);
        defer listing.deinit();

        const opts: scan_mod.Options = .{ .max_depth = @intCast(scan_opts.max_depth - depth) };
        // An unreadable folder keeps its own entry and lists nothing, as in a scan.
        scan_mod.scan(&listing, abs, opts) catch return;
        const n = listing.count();
        if (n == 0) return;

        const ids = try d.gpa.alloc(u32, n);
        defer d.gpa.free(ids);

        const v = listing.view();
        var sub_buf: [std.posix.PATH_MAX]u8 = undefined;
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        for (0..n) |i| {
            const up = v.parent[i];
            assert(up == no_parent or up < i);
            const parent = if (up == no_parent) dir_id else ids[up];
            ids[i] = try d.overlay.add(parent, v.name(@intCast(i)), v.flags[i]);
            const sub = v.relativePath(@intCast(i), &sub_buf) orelse continue;
            const full = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ rel_dir, sub }) catch continue;
            try d.putPath(full, ids[i]);
        }
        d.edits += 1;
    }

    fn findOverlay(d: *Delta, rel: []const u8) ?u32 {
        const id = d.by_path.get(rel) orelse return null;
        const v = d.overlay.view();
        const scope: search_mod.Scope = .{ .dead = d.overlay_dead.items };
        if (scope.hides(&v, id)) return null;
        return id;
    }

    /// The visible base id at `rel`, or null when the base lacks it or a
    /// tombstone covers it.
    fn findBase(d: *Delta, base: *const index.View, rel: []const u8) !?u32 {
        var parent: u32 = no_parent;
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |comp| {
            const end = @intFromPtr(comp.ptr) - @intFromPtr(rel.ptr) + comp.len;
            const last = end == rel.len;
            const prefix = rel[0..end];
            const cached = if (last) null else d.base_dirs.get(prefix);
            const id = cached orelse (try d.baseChild(base, parent, comp)) orelse return null;
            if (!last) {
                if (!base.flags[id].dir) return null;
                if (cached == null) try d.base_dirs.put(d.gpa, try d.dupe(prefix), id);
            }
            parent = id;
        }
        if (parent == no_parent) return null;
        const scope: search_mod.Scope = .{ .dead = d.base_dead.items };
        if (scope.hides(base, parent)) return null;
        return parent;
    }

    fn baseChild(d: *Delta, base: *const index.View, parent: u32, name: []const u8) !?u32 {
        const span = d.child_spans.get(parent) orelse found: {
            const s = childSpan(base, parent);
            try d.child_spans.put(d.gpa, parent, s);
            break :found s;
        };
        assert(span.lo <= span.hi);
        assert(span.hi <= base.count());
        for (span.lo..span.hi) |j| {
            if (base.parent[j] == parent and std.mem.eql(u8, base.name(@intCast(j)), name)) {
                return @intCast(j);
            }
        }
        return null;
    }

    fn killOverlay(d: *Delta, id: u32) !void {
        assert(id < d.overlay.count());
        if (try insertSorted(d.gpa, &d.overlay_dead, id)) d.edits += 1;
    }

    fn killBase(d: *Delta, id: u32) !void {
        if (try insertSorted(d.gpa, &d.base_dead, id)) d.edits += 1;
    }

    fn isGhost(d: *const Delta, id: u32) bool {
        return search_mod.sortedContains(d.overlay_ghost.items, id);
    }

    fn putPath(d: *Delta, rel: []const u8, id: u32) !void {
        assert(id < d.overlay.count());
        const gop = try d.by_path.getOrPut(d.gpa, rel);
        if (!gop.found_existing) gop.key_ptr.* = try d.dupe(rel);
        gop.value_ptr.* = id;
    }

    fn dupe(d: *Delta, s: []const u8) ![]const u8 {
        return d.strings.allocator().dupe(u8, s);
    }
};

fn childSpan(base: *const index.View, parent: u32) Span {
    const n = base.count();
    const start: u32 = if (parent == no_parent) 0 else parent + 1;
    var lo: u32 = n;
    var hi: u32 = 0;
    var j = start;
    while (j < n) : (j += 1) {
        if (base.parent[j] == parent) {
            lo = @min(lo, j);
            hi = j + 1;
        }
    }
    if (lo >= hi) return .{ .lo = 0, .hi = 0 };
    assert(hi <= n);
    return .{ .lo = lo, .hi = hi };
}

fn dirname(rel: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return "";
    return rel[0..slash];
}

/// Whether a full scan could have indexed `rel`: no hidden component, no
/// pruned folder above it, and within the scan's depth.
fn indexable(rel: []const u8) bool {
    if (rel.len == 0) return false;
    var depth: u32 = 0;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |comp| {
        depth += 1;
        if (depth > scan_opts.max_depth) return false;
        const last = it.index == null;
        if (!scan_mod.keep(comp, !last, scan_opts)) return false;
    }
    return depth > 0;
}

/// True when `id` was not there yet.
fn insertSorted(gpa: std.mem.Allocator, list: *std.ArrayList(u32), id: u32) !bool {
    var lo: usize = 0;
    var hi: usize = list.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (list.items[mid] == id) return false;
        if (list.items[mid] < id) lo = mid + 1 else hi = mid;
    }
    try list.insert(gpa, lo, id);
    assert(list.items[lo] == id);
    return true;
}

/// The base with `delta` folded in, minus ghosts and tombstoned subtrees, as
/// a table ready to write. Base entries keep their order; overlay entries
/// follow.
pub fn compact(gpa: std.mem.Allocator, base: ?*const index.View, delta: *const Delta) !index.Builder {
    const gone: u32 = no_parent - 1;
    var b = index.Builder.init(gpa);
    errdefer b.deinit();
    try b.setRoot(delta.root());

    const base_n: u32 = if (base) |v| v.count() else 0;
    const base_ids = try gpa.alloc(u32, base_n);
    defer gpa.free(base_ids);

    if (base) |v| {
        for (0..base_n) |j| {
            const up = v.parent[j];
            const parent = if (up == no_parent) no_parent else if (up < j) base_ids[up] else gone;
            if (parent == gone or search_mod.sortedContains(delta.base_dead.items, @intCast(j))) {
                base_ids[j] = gone;
                continue;
            }
            base_ids[j] = try b.add(parent, v.name(@intCast(j)), v.flags[j]);
        }
    }

    const ov = delta.overlay.view();
    const ov_ids = try gpa.alloc(u32, ov.count());
    defer gpa.free(ov_ids);

    for (0..ov.count()) |i| {
        const id: u32 = @intCast(i);
        const up = ov.parent[i];
        assert(up == no_parent or up < i);
        const parent = if (up == no_parent) no_parent else ov_ids[up];
        if (parent == gone or search_mod.sortedContains(delta.overlay_dead.items, id)) {
            ov_ids[i] = gone;
            continue;
        }
        if (delta.isGhost(id)) {
            const bid = delta.ghost_base.get(id) orelse gone;
            ov_ids[i] = if (bid < base_n) base_ids[bid] else gone;
            continue;
        }
        ov_ids[i] = try b.add(parent, ov.name(id), ov.flags[i]);
    }
    return b;
}

const t = std.testing;

/// A home folder on disk, its base index mapped, and a delta over it.
const Fixture = struct {
    tmp: t.TmpDir,
    root_buf: [std.posix.PATH_MAX]u8 = undefined,
    root: []const u8 = "",
    base: index.Builder = undefined,
    delta: Delta = undefined,

    fn init(f: *Fixture, files: []const []const u8) !void {
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        for (files) |p| try f.write(p);
        f.root = f.root_buf[0..try f.tmp.dir.realPath(t.io, &f.root_buf)];
        f.base = .init(t.allocator);
        try scan_mod.scan(&f.base, f.root, .{});
        f.delta = try .init(t.allocator, f.root);
    }

    fn deinit(f: *Fixture) void {
        f.delta.deinit();
        f.base.deinit();
        f.tmp.cleanup();
    }

    fn write(f: *Fixture, p: []const u8) !void {
        if (std.fs.path.dirname(p)) |dir| try f.tmp.dir.createDirPath(t.io, dir);
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = p, .data = "" });
    }

    fn apply(f: *Fixture, rel: []const u8) !void {
        const v = f.base.view();
        try f.delta.apply(&v, rel);
    }

    /// The top hit's path for `q`, read through a frozen copy like a query.
    fn top(f: *Fixture, q: []const u8, buf: []u8) !?[]const u8 {
        const frozen = try f.delta.freeze(t.allocator);
        defer frozen.destroy(t.allocator);
        const l: Layers = .{
            .base = f.base.view(),
            .base_dead = frozen.base_dead,
            .overlay = frozen.overlay,
            .overlay_dead = frozen.overlay_dead,
            .overlay_ghost = frozen.overlay_ghost,
        };
        var hits: [8]search_mod.Hit = undefined;
        const n = l.search(q, &hits);
        if (n == 0) return null;
        return l.relativePath(hits[0].id, buf);
    }

    fn found(f: *Fixture, q: []const u8, want: []const u8) !bool {
        var buf: [256]u8 = undefined;
        const got = try f.top(q, &buf) orelse return false;
        return std.mem.eql(u8, got, want);
    }
};

test "a file created after the scan is found under its existing folder" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{ "Documents/tax/2024.pdf", "notes.txt" });
    defer f.deinit();
    try t.expect(!try f.found("invoice", "Documents/tax/invoice-2025.pdf"));

    try f.write("Documents/tax/invoice-2025.pdf");
    try f.apply("Documents/tax/invoice-2025.pdf");

    try t.expect(try f.found("invoice", "Documents/tax/invoice-2025.pdf"));
    try t.expect(try f.found("tax/invoice", "Documents/tax/invoice-2025.pdf"));
    // The copied folders carry the path; they are not new hits.
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("Documents/tax", (try f.top("tax", &buf)).?);
    try t.expectEqual(@as(u64, 1), f.delta.edits);
}

test "a deleted file and a deleted folder's contents leave results" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{ "Music/albums/kind-of-blue.flac", "Music/albums/giant-steps.flac", "readme.md" });
    defer f.deinit();
    try t.expect(try f.found("kind", "Music/albums/kind-of-blue.flac"));

    try f.tmp.dir.deleteTree(t.io, "Music/albums");
    try f.apply("Music/albums");

    try t.expect(!try f.found("kind", "Music/albums/kind-of-blue.flac"));
    try t.expect(!try f.found("giant", "Music/albums/giant-steps.flac"));
    try t.expect(try f.found("readme", "readme.md"));

    try f.tmp.dir.deleteFile(t.io, "readme.md");
    try f.apply("readme.md");
    try t.expect(!try f.found("readme", "readme.md"));
}

test "the event verb does not matter: an unchanged path is no edit" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{ "a/b.txt", "c.txt" });
    defer f.deinit();
    try f.apply("a/b.txt");
    try f.apply("a");
    try f.apply("gone.txt");
    try t.expectEqual(@as(u64, 0), f.delta.edits);
    try t.expectEqual(@as(usize, 0), f.delta.journal.count());
}

test "a moved-in folder is listed whole from one event" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{"Documents/old.txt"});
    defer f.deinit();
    try f.write("Downloads/project/src/main.zig");
    try f.write("Downloads/project/README.md");

    try f.apply("Downloads/project");

    try t.expect(try f.found("main.zig", "Downloads/project/src/main.zig"));
    try t.expect(try f.found("README", "Downloads/project/README.md"));
    // A later event inside it finds the listed entry, not a second copy.
    try f.apply("Downloads/project/src/main.zig");
    const before = f.delta.overlay.count();
    try f.apply("Downloads/project/README.md");
    try t.expectEqual(before, f.delta.overlay.count());
}

test "a deleted then recreated folder shows only what is there now" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{ "work/alpha.txt", "work/beta.txt" });
    defer f.deinit();
    try f.write("work/gamma.txt");
    try f.apply("work/gamma.txt");
    try t.expect(try f.found("gamma", "work/gamma.txt"));

    try f.tmp.dir.deleteTree(t.io, "work");
    try f.apply("work");
    try t.expect(!try f.found("gamma", "work/gamma.txt"));
    try f.write("work/delta.txt");
    try f.apply("work");

    try t.expect(try f.found("delta", "work/delta.txt"));
    try t.expect(!try f.found("alpha", "work/alpha.txt"));
    try t.expect(!try f.found("gamma", "work/gamma.txt"));
}

test "hidden and pruned paths stay out, as in a scan" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{"keep.txt"});
    defer f.deinit();
    try f.write(".secret/x.txt");
    try f.write("app/node_modules/left-pad/index.js");
    try f.write("app/.env");
    try f.apply(".secret/x.txt");
    try f.apply("app/node_modules/left-pad/index.js");
    try f.apply("app/.env");
    try f.apply("app/node_modules");
    try t.expectEqual(@as(u32, 0), f.delta.overlay.count());
}

test "a path that turns from a file into a folder changes kind" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{"thing"});
    defer f.deinit();
    try f.tmp.dir.deleteFile(t.io, "thing");
    try f.write("thing/inner.txt");
    try f.apply("thing");

    var buf: [256]u8 = undefined;
    const frozen = try f.delta.freeze(t.allocator);
    defer frozen.destroy(t.allocator);
    const l: Layers = .{
        .base = f.base.view(),
        .base_dead = frozen.base_dead,
        .overlay = frozen.overlay,
        .overlay_dead = frozen.overlay_dead,
        .overlay_ghost = frozen.overlay_ghost,
    };
    var hits: [8]search_mod.Hit = undefined;
    const n = l.search("thing", &hits);
    try t.expect(n >= 1);
    try t.expect(l.isDir(hits[0].id));
    try t.expect(hits[0].id & overlay_tag != 0);
    try t.expect(try f.found("inner", "thing/inner.txt"));
    try t.expectEqualStrings("thing", l.relativePath(hits[0].id, &buf).?);
}

test "compaction folds the overlay and tombstones into one table" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{ "Documents/tax/2024.pdf", "Documents/tax/2023.pdf", "notes.txt" });
    defer f.deinit();
    try f.write("Documents/tax/2025.pdf");
    try f.write("Pictures/cat.png");
    try f.tmp.dir.deleteFile(t.io, "Documents/tax/2023.pdf");
    for ([_][]const u8{ "Documents/tax/2025.pdf", "Pictures/cat.png", "Documents/tax/2023.pdf" }) |p| try f.apply(p);

    const v = f.base.view();
    var merged = try compact(t.allocator, &v, &f.delta);
    defer merged.deinit();

    var fresh = index.Builder.init(t.allocator);
    defer fresh.deinit();
    try scan_mod.scan(&fresh, f.root, .{});
    try t.expectEqual(fresh.count(), merged.count());
    try t.expectEqualStrings(f.root, merged.view().root);

    var want: std.StringHashMapUnmanaged(void) = .empty;
    defer want.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    for (0..fresh.count()) |i| {
        const p = fresh.view().relativePath(@intCast(i), &buf).?;
        try want.put(t.allocator, try arena.allocator().dupe(u8, p), {});
    }
    for (0..merged.count()) |i| {
        const p = merged.view().relativePath(@intCast(i), &buf).?;
        try t.expect(want.contains(p));
    }
}

test "layer ids name their table and a stale overlay id finds nothing" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{"a.txt"});
    defer f.deinit();
    const l: Layers = .{ .base = f.base.view() };
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("a.txt", l.relativePath(0, &buf).?);
    try t.expect(l.relativePath(overlay_tag | 0, &buf) == null);
    try t.expect(!l.isDir(overlay_tag | 3));
    try t.expectEqual(@as(u32, 1), l.count());
}
