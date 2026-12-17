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
const mask = @import("mask.zig");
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

const initial_overlay_entries: u32 = compact_after + 64;
const initial_overlay_names: usize = 128 * 1024;

/// A reference-counted immutable slice of sorted `u32` ids shared across
/// `Frozen` snapshots until the corresponding list in `Delta` changes.
const SharedU32 = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    items: []u32,

    fn create(gpa: std.mem.Allocator, src: []const u32) !*SharedU32 {
        const items = try gpa.dupe(u32, src);
        errdefer gpa.free(items);
        const s = try gpa.create(SharedU32);
        s.* = .{ .gpa = gpa, .items = items };
        return s;
    }

    fn retain(s: *SharedU32) *SharedU32 {
        const prev = s.refs.fetchAdd(1, .monotonic);
        assert(prev > 0);
        assert(prev < std.math.maxInt(u32));
        return s;
    }

    fn release(s: *SharedU32) void {
        const prev = s.refs.fetchSub(1, .acq_rel);
        assert(prev > 0);
        if (prev == 1) {
            const gpa = s.gpa;
            gpa.free(s.items);
            gpa.destroy(s);
        }
    }
};

/// A reference-counted, fixed-capacity append-only slab backing `Delta.overlay`.
/// The updater writes only past `entry_count` / `names_len`; readers hold a
/// retained reference and read immutable prefix slices `0..count`.
const OverlaySlab = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    entry_cap: u32,
    names_cap: usize,
    path_mask: []u32,
    name_mask: []u32,
    parent: []u32,
    name_off: []u32,
    name_len: []u16,
    flags: []index.Flags,
    depth: []u8,
    names: []u8,
    root: []u8,

    fn create(gpa: std.mem.Allocator, entry_cap: u32, names_cap: usize, root_path: []const u8) !*OverlaySlab {
        assert(entry_cap > 0);
        const path_mask = try gpa.alloc(u32, entry_cap);
        errdefer gpa.free(path_mask);
        const name_mask = try gpa.alloc(u32, entry_cap);
        errdefer gpa.free(name_mask);
        const parent = try gpa.alloc(u32, entry_cap);
        errdefer gpa.free(parent);
        const name_off = try gpa.alloc(u32, entry_cap);
        errdefer gpa.free(name_off);
        const name_len = try gpa.alloc(u16, entry_cap);
        errdefer gpa.free(name_len);
        const flags = try gpa.alloc(index.Flags, entry_cap);
        errdefer gpa.free(flags);
        const depth = try gpa.alloc(u8, entry_cap);
        errdefer gpa.free(depth);
        const names = try gpa.alloc(u8, names_cap);
        errdefer gpa.free(names);
        const root = try gpa.dupe(u8, root_path);
        errdefer gpa.free(root);
        const s = try gpa.create(OverlaySlab);
        s.* = .{
            .gpa = gpa,
            .entry_cap = entry_cap,
            .names_cap = names_cap,
            .path_mask = path_mask,
            .name_mask = name_mask,
            .parent = parent,
            .name_off = name_off,
            .name_len = name_len,
            .flags = flags,
            .depth = depth,
            .names = names,
            .root = root,
        };
        return s;
    }

    fn retain(s: *OverlaySlab) *OverlaySlab {
        const prev = s.refs.fetchAdd(1, .monotonic);
        assert(prev > 0);
        assert(prev < std.math.maxInt(u32));
        return s;
    }

    fn release(s: *OverlaySlab) void {
        const prev = s.refs.fetchSub(1, .acq_rel);
        assert(prev > 0);
        if (prev == 1) {
            const gpa = s.gpa;
            gpa.free(s.path_mask);
            gpa.free(s.name_mask);
            gpa.free(s.parent);
            gpa.free(s.name_off);
            gpa.free(s.name_len);
            gpa.free(s.flags);
            gpa.free(s.depth);
            gpa.free(s.names);
            gpa.free(s.root);
            gpa.destroy(s);
        }
    }

    fn prefixView(s: *const OverlaySlab, entry_count: u32, names_len: usize) index.View {
        assert(entry_count <= s.entry_cap);
        assert(names_len <= s.names_cap);
        return .{
            .path_mask = s.path_mask[0..entry_count],
            .name_mask = s.name_mask[0..entry_count],
            .parent = s.parent[0..entry_count],
            .name_off = s.name_off[0..entry_count],
            .name_len = s.name_len[0..entry_count],
            .flags = s.flags[0..entry_count],
            .depth = s.depth[0..entry_count],
            .names = s.names[0..names_len],
            .root = s.root,
        };
    }
};

const Overlay = struct {
    gpa: std.mem.Allocator,
    root: []const u8,
    slab: ?*OverlaySlab = null,
    entry_count: u32 = 0,
    names_len: usize = 0,
    slab_allocs: u32 = 0,

    fn deinit(o: *Overlay) void {
        if (o.slab) |s| s.release();
        o.* = undefined;
    }

    pub fn count(o: *const Overlay) u32 {
        return o.entry_count;
    }

    fn isDir(o: *const Overlay, id: u32) bool {
        assert(id < o.entry_count);
        return o.slab.?.flags[id].dir;
    }

    fn view(o: *const Overlay) index.View {
        if (o.slab) |s| return s.prefixView(o.entry_count, o.names_len);
        return .{
            .path_mask = &.{},
            .name_mask = &.{},
            .parent = &.{},
            .name_off = &.{},
            .name_len = &.{},
            .flags = &.{},
            .depth = &.{},
            .names = &.{},
            .root = o.root,
        };
    }

    fn ensureUnusedCapacity(o: *Overlay, extra_entries: u32, extra_names: usize) !void {
        const need_entries = std.math.add(u32, o.entry_count, extra_entries) catch return error.IndexTooLarge;
        if (need_entries >= no_parent) return error.IndexTooLarge;
        const need_names = std.math.add(usize, o.names_len, extra_names) catch return error.IndexTooLarge;
        if (need_names > std.math.maxInt(u32)) return error.IndexTooLarge;

        if (o.slab) |s| {
            if (need_entries <= s.entry_cap and need_names <= s.names_cap) return;
            const doubled_entries = std.math.mul(u32, s.entry_cap, 2) catch no_parent - 1;
            const new_entry_cap = @min(no_parent - 1, @max(doubled_entries, need_entries));
            const doubled_names = std.math.mul(usize, s.names_cap, 2) catch std.math.maxInt(u32);
            const new_names_cap = @min(@as(usize, std.math.maxInt(u32)), @max(doubled_names, need_names));
            const next = try OverlaySlab.create(o.gpa, new_entry_cap, new_names_cap, o.root);
            const n = o.entry_count;
            if (n > 0) {
                @memcpy(next.path_mask[0..n], s.path_mask[0..n]);
                @memcpy(next.name_mask[0..n], s.name_mask[0..n]);
                @memcpy(next.parent[0..n], s.parent[0..n]);
                @memcpy(next.name_off[0..n], s.name_off[0..n]);
                @memcpy(next.name_len[0..n], s.name_len[0..n]);
                @memcpy(next.flags[0..n], s.flags[0..n]);
                @memcpy(next.depth[0..n], s.depth[0..n]);
            }
            if (o.names_len > 0) {
                @memcpy(next.names[0..o.names_len], s.names[0..o.names_len]);
            }
            s.release();
            o.slab = next;
            o.slab_allocs += 1;
            return;
        }

        const entry_cap = @min(no_parent - 1, @max(initial_overlay_entries, need_entries));
        const names_cap = @min(@as(usize, std.math.maxInt(u32)), @max(initial_overlay_names, need_names));
        o.slab = try OverlaySlab.create(o.gpa, entry_cap, names_cap, o.root);
        o.slab_allocs += 1;
    }

    fn add(o: *Overlay, parent: u32, entry_name: []const u8, flags: index.Flags) !u32 {
        return o.addWithMask(parent, entry_name, flags, mask.of(entry_name));
    }

    fn addWithMask(o: *Overlay, parent: u32, entry_name: []const u8, flags: index.Flags, nm: u32) !u32 {
        if (entry_name.len > std.math.maxInt(u16)) return error.NameTooLong;
        if (entry_name.len > std.math.maxInt(u32) - o.names_len) return error.IndexTooLarge;
        const id = o.entry_count;
        if (id == no_parent) return error.IndexTooLarge;
        if (parent != no_parent and parent >= id) return error.CorruptIndex;

        try o.ensureUnusedCapacity(1, entry_name.len);
        const s = o.slab.?;
        const inherited = if (parent == no_parent) 0 else s.path_mask[parent];
        s.path_mask[id] = nm | inherited;
        s.name_mask[id] = nm;
        s.parent[id] = parent;
        s.name_off[id] = @intCast(o.names_len);
        s.name_len[id] = @intCast(entry_name.len);
        s.flags[id] = flags;
        const up: u8 = if (parent == no_parent) 0 else s.depth[parent];
        s.depth[id] = up +| 1;
        @memcpy(s.names[o.names_len..][0..entry_name.len], entry_name);
        o.names_len += entry_name.len;
        o.entry_count = id + 1;
        return id;
    }
};

/// A `Delta` snapshot for readers. Immutable; retains a prefix of the
/// append-only overlay slab and shared sorted tombstone/ghost slices.
pub const Frozen = struct {
    slab: ?*OverlaySlab,
    owned_root: ?[]u8,
    base_dead_buf: ?*SharedU32,
    overlay_dead_buf: ?*SharedU32,
    overlay_ghost_buf: ?*SharedU32,
    overlay: index.View,
    base_dead: []const u32,
    overlay_dead: []const u32,
    overlay_ghost: []const u32,

    pub fn destroy(f: *Frozen, gpa: std.mem.Allocator) void {
        if (f.slab) |s| s.release();
        if (f.owned_root) |r| gpa.free(r);
        if (f.base_dead_buf) |b| b.release();
        if (f.overlay_dead_buf) |b| b.release();
        if (f.overlay_ghost_buf) |b| b.release();
        gpa.destroy(f);
    }
};

/// Compressed sparse row (CSR) child index over one immutable base table,
/// built lazily in a single O(N) pass on the first uncached base lookup.
const BaseChildren = struct {
    base_len: u32,
    offsets: []u32,
    children: []u32,

    fn build(gpa: std.mem.Allocator, base: *const index.View) !BaseChildren {
        const n = base.count();
        const offsets = try gpa.alloc(u32, @as(usize, n) + 2);
        errdefer gpa.free(offsets);
        @memset(offsets, 0);

        for (0..n) |i| {
            const p = base.parent[i];
            if (p != no_parent and p >= i) continue;
            const slot: usize = if (p == no_parent) 0 else @as(usize, p) + 1;
            offsets[slot + 1] += 1;
        }
        for (1..@as(usize, n) + 2) |s| {
            offsets[s] += offsets[s - 1];
        }
        const total = offsets[@as(usize, n) + 1];
        const children = try gpa.alloc(u32, total);
        errdefer gpa.free(children);

        const write = try gpa.dupe(u32, offsets[0 .. @as(usize, n) + 1]);
        defer gpa.free(write);

        for (0..n) |i| {
            const p = base.parent[i];
            if (p != no_parent and p >= i) continue;
            const slot: usize = if (p == no_parent) 0 else @as(usize, p) + 1;
            children[write[slot]] = @intCast(i);
            write[slot] += 1;
        }
        return .{ .base_len = n, .offsets = offsets, .children = children };
    }

    fn slice(bc: *const BaseChildren, parent: u32) []const u32 {
        const slot: usize = if (parent == no_parent) 0 else @as(usize, parent) + 1;
        if (slot + 1 >= bc.offsets.len) return &.{};
        return bc.children[bc.offsets[slot]..bc.offsets[slot + 1]];
    }

    fn deinit(bc: *BaseChildren, gpa: std.mem.Allocator) void {
        gpa.free(bc.offsets);
        gpa.free(bc.children);
        bc.* = undefined;
    }
};

/// The updater's mutable changes over one base. Single-threaded: only the
/// updater touches it, and readers see `freeze` snapshots.
pub const Delta = struct {
    gpa: std.mem.Allocator,
    /// Owns every path string below: root, lookup keys, and the journal.
    strings: std.heap.ArenaAllocator,
    root_path: []const u8,
    overlay: Overlay,
    /// Sorted. Hides an overlay entry and everything under it.
    overlay_dead: std.ArrayList(u32) = .empty,
    /// Sorted. Overlay folders standing in for a base folder.
    overlay_ghost: std.ArrayList(u32) = .empty,
    /// The base id behind each ghost, keyed by overlay id.
    ghost_base: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Sorted. Base ids deleted on disk, each hiding its subtree.
    base_dead: std.ArrayList(u32) = .empty,
    /// Cached shared slices for unchanged sorted lists across freezes.
    frozen_base_dead: ?*SharedU32 = null,
    frozen_overlay_dead: ?*SharedU32 = null,
    frozen_overlay_ghost: ?*SharedU32 = null,
    /// Root-relative path to the newest overlay entry at that path.
    by_path: std.StringHashMapUnmanaged(u32) = .empty,
    /// Root-relative folder path to its base id.
    base_dirs: std.StringHashMapUnmanaged(u32) = .empty,
    /// Lazy CSR child index over the base table, built on first base lookup.
    base_children: ?BaseChildren = null,
    /// Paths whose change readers saw, in order, for replay onto a new base.
    journal: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// Bumped on every change a reader would see.
    edits: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, root_path: []const u8) !Delta {
        if (root_path.len > std.math.maxInt(u32)) return error.NameTooLong;
        var strings: std.heap.ArenaAllocator = .init(gpa);
        errdefer strings.deinit();
        const owned_root = try strings.allocator().dupe(u8, root_path);
        const d: Delta = .{
            .gpa = gpa,
            .strings = strings,
            .root_path = owned_root,
            .overlay = .{ .gpa = gpa, .root = owned_root },
        };
        assert(d.overlay.count() == 0);
        return d;
    }

    pub fn deinit(d: *Delta) void {
        if (d.frozen_base_dead) |s| s.release();
        if (d.frozen_overlay_dead) |s| s.release();
        if (d.frozen_overlay_ghost) |s| s.release();
        if (d.base_children) |*bc| bc.deinit(d.gpa);
        d.overlay_dead.deinit(d.gpa);
        d.overlay_ghost.deinit(d.gpa);
        d.ghost_base.deinit(d.gpa);
        d.base_dead.deinit(d.gpa);
        d.by_path.deinit(d.gpa);
        d.base_dirs.deinit(d.gpa);
        d.journal.deinit(d.gpa);
        d.overlay.deinit();
        d.strings.deinit();
        d.* = undefined;
    }

    pub fn root(d: *const Delta) []const u8 {
        return d.root_path;
    }

    /// Overlay entries plus tombstones: what compaction is triggered on.
    pub fn size(d: *const Delta) u32 {
        return d.overlay.count() + @as(u32, @intCast(d.base_dead.items.len));
    }

    pub fn freeze(d: *Delta, gpa: std.mem.Allocator) !*Frozen {
        const f = try gpa.create(Frozen);
        errdefer gpa.destroy(f);

        const slab: ?*OverlaySlab = if (d.overlay.slab) |s| s.retain() else null;
        errdefer if (slab) |s| s.release();

        const owned_root: ?[]u8 = if (slab == null and d.root_path.len > 0)
            try gpa.dupe(u8, d.root_path)
        else
            null;
        errdefer if (owned_root) |r| gpa.free(r);

        const base_dead_buf = try freezeList(d.gpa, &d.frozen_base_dead, d.base_dead.items);
        errdefer if (base_dead_buf) |b| b.release();

        const overlay_dead_buf = try freezeList(d.gpa, &d.frozen_overlay_dead, d.overlay_dead.items);
        errdefer if (overlay_dead_buf) |b| b.release();

        const overlay_ghost_buf = try freezeList(d.gpa, &d.frozen_overlay_ghost, d.overlay_ghost.items);
        errdefer if (overlay_ghost_buf) |b| b.release();

        const overlay_view: index.View = if (slab) |s|
            s.prefixView(d.overlay.entry_count, d.overlay.names_len)
        else
            .{
                .path_mask = &.{},
                .name_mask = &.{},
                .parent = &.{},
                .name_off = &.{},
                .name_len = &.{},
                .flags = &.{},
                .depth = &.{},
                .names = &.{},
                .root = owned_root orelse &.{},
            };

        f.* = .{
            .slab = slab,
            .owned_root = owned_root,
            .base_dead_buf = base_dead_buf,
            .overlay_dead_buf = overlay_dead_buf,
            .overlay_ghost_buf = overlay_ghost_buf,
            .overlay = overlay_view,
            .base_dead = if (base_dead_buf) |b| b.items else &.{},
            .overlay_dead = if (overlay_dead_buf) |b| b.items else &.{},
            .overlay_ghost = if (overlay_ghost_buf) |b| b.items else &.{},
        };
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
                if (try insertSorted(d.gpa, &d.overlay_ghost, id)) invalidateList(&d.frozen_overlay_ghost);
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
        try d.overlay.ensureUnusedCapacity(n, v.names.len);
        var sub_buf: [std.posix.PATH_MAX]u8 = undefined;
        var path_buf: [std.posix.PATH_MAX]u8 = undefined;
        for (0..n) |i| {
            const up = v.parent[i];
            assert(up == no_parent or up < i);
            const parent = if (up == no_parent) dir_id else ids[up];
            ids[i] = try d.overlay.addWithMask(parent, v.name(@intCast(i)), v.flags[i], v.name_mask[i]);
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
        if (base.count() == 0) return null;
        if (d.base_children == null) {
            d.base_children = try BaseChildren.build(d.gpa, base);
        }
        const bc = &d.base_children.?;
        assert(bc.base_len == base.count());
        for (bc.slice(parent)) |cid| {
            if (std.mem.eql(u8, base.name(cid), name)) return cid;
        }
        return null;
    }

    fn killOverlay(d: *Delta, id: u32) !void {
        assert(id < d.overlay.count());
        if (try insertSorted(d.gpa, &d.overlay_dead, id)) {
            invalidateList(&d.frozen_overlay_dead);
            d.edits += 1;
        }
    }

    fn killBase(d: *Delta, id: u32) !void {
        if (try insertSorted(d.gpa, &d.base_dead, id)) {
            invalidateList(&d.frozen_base_dead);
            d.edits += 1;
        }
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

fn freezeList(gpa: std.mem.Allocator, cache: *?*SharedU32, items: []const u32) !?*SharedU32 {
    if (items.len == 0) return null;
    if (cache.*) |existing| return existing.retain();
    const created = try SharedU32.create(gpa, items);
    cache.* = created;
    return created.retain();
}

fn invalidateList(cache: *?*SharedU32) void {
    if (cache.*) |s| {
        s.release();
        cache.* = null;
    }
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
/// a table ready to write. Surviving base and overlay entries are emitted in
/// parent-grouped tree order while keeping `parent < child`.
pub fn compact(gpa: std.mem.Allocator, base: ?*const index.View, delta: *const Delta) !index.Builder {
    const gone: u32 = no_parent - 1;
    var b = index.Builder.init(gpa);
    errdefer b.deinit();
    try b.setRoot(delta.root());

    const base_n: u32 = if (base) |v| v.count() else 0;
    const ov = delta.overlay.view();
    const ov_n: u32 = ov.count();
    const node_count: usize = @as(usize, base_n) + @as(usize, ov_n);
    if (node_count == 0) return b;

    const base_alive = try gpa.alloc(bool, base_n);
    defer gpa.free(base_alive);
    const ov_resolved = try gpa.alloc(u32, ov_n);
    defer gpa.free(ov_resolved);
    const ov_parent_slot = try gpa.alloc(u32, ov_n);
    defer gpa.free(ov_parent_slot);

    const offsets = try gpa.alloc(u32, node_count + 2);
    defer gpa.free(offsets);
    @memset(offsets, 0);

    var surviving_count: u32 = 0;
    var surviving_names: usize = 0;

    if (base) |v| {
        var dead_idx: usize = 0;
        for (0..base_n) |j| {
            const id: u32 = @intCast(j);
            while (dead_idx < delta.base_dead.items.len and delta.base_dead.items[dead_idx] < id) {
                dead_idx += 1;
            }
            const is_dead = dead_idx < delta.base_dead.items.len and delta.base_dead.items[dead_idx] == id;
            const up = v.parent[j];
            const parent_ok = up == no_parent or (up < id and base_alive[up]);
            if (!parent_ok or is_dead) {
                base_alive[j] = false;
                continue;
            }
            base_alive[j] = true;
            const slot: usize = if (up == no_parent) 0 else @as(usize, up) + 1;
            offsets[slot + 1] += 1;
            surviving_count += 1;
            surviving_names += v.name_len[j];
        }
    }

    var ov_dead_idx: usize = 0;
    var ov_ghost_idx: usize = 0;
    for (0..ov_n) |i| {
        const id: u32 = @intCast(i);
        while (ov_dead_idx < delta.overlay_dead.items.len and delta.overlay_dead.items[ov_dead_idx] < id) {
            ov_dead_idx += 1;
        }
        const is_dead = ov_dead_idx < delta.overlay_dead.items.len and delta.overlay_dead.items[ov_dead_idx] == id;
        while (ov_ghost_idx < delta.overlay_ghost.items.len and delta.overlay_ghost.items[ov_ghost_idx] < id) {
            ov_ghost_idx += 1;
        }
        const is_ghost = ov_ghost_idx < delta.overlay_ghost.items.len and delta.overlay_ghost.items[ov_ghost_idx] == id;

        const up = ov.parent[i];
        assert(up == no_parent or up < id);
        const parent_node = if (up == no_parent) no_parent else ov_resolved[up];
        if (parent_node == gone or is_dead) {
            ov_resolved[i] = gone;
            ov_parent_slot[i] = gone;
            continue;
        }
        if (is_ghost) {
            const bid = delta.ghost_base.get(id) orelse gone;
            ov_resolved[i] = if (bid < base_n and base_alive[bid]) bid else gone;
            ov_parent_slot[i] = gone;
            continue;
        }
        ov_resolved[i] = base_n + id;
        const slot: u32 = if (parent_node == no_parent) 0 else parent_node + 1;
        ov_parent_slot[i] = slot;
        offsets[@as(usize, slot) + 1] += 1;
        surviving_count += 1;
        surviving_names += ov.name_len[i];
    }

    if (surviving_count == 0) return b;

    for (1..node_count + 2) |s| {
        offsets[s] += offsets[s - 1];
    }
    assert(offsets[node_count + 1] == surviving_count);

    const children = try gpa.alloc(u32, surviving_count);
    defer gpa.free(children);
    const write = try gpa.dupe(u32, offsets[0 .. node_count + 1]);
    defer gpa.free(write);

    if (base) |v| {
        for (0..base_n) |j| {
            if (!base_alive[j]) continue;
            const up = v.parent[j];
            const slot: usize = if (up == no_parent) 0 else @as(usize, up) + 1;
            children[write[slot]] = @intCast(j);
            write[slot] += 1;
        }
    }
    for (0..ov_n) |i| {
        const slot = ov_parent_slot[i];
        if (slot == gone) continue;
        children[write[slot]] = base_n + @as(u32, @intCast(i));
        write[slot] += 1;
    }

    try b.ensureCapacity(surviving_count, surviving_names);

    const QueueItem = struct { node: u32, new_id: u32 };
    const queue = try gpa.alloc(QueueItem, surviving_count);
    defer gpa.free(queue);
    var q_head: usize = 0;
    var q_tail: usize = 0;

    for (children[offsets[0]..offsets[1]]) |child_node| {
        const new_id = try appendCompactNode(&b, base, &ov, base_n, no_parent, child_node);
        const child_slot = @as(usize, child_node) + 1;
        if (offsets[child_slot] < offsets[child_slot + 1]) {
            queue[q_tail] = .{ .node = child_node, .new_id = new_id };
            q_tail += 1;
        }
    }
    while (q_head < q_tail) : (q_head += 1) {
        const item = queue[q_head];
        const slot = @as(usize, item.node) + 1;
        for (children[offsets[slot]..offsets[slot + 1]]) |child_node| {
            const new_id = try appendCompactNode(&b, base, &ov, base_n, item.new_id, child_node);
            const child_slot = @as(usize, child_node) + 1;
            if (offsets[child_slot] < offsets[child_slot + 1]) {
                queue[q_tail] = .{ .node = child_node, .new_id = new_id };
                q_tail += 1;
            }
        }
    }
    assert(b.count() == surviving_count);
    return b;
}

fn appendCompactNode(
    b: *index.Builder,
    base: ?*const index.View,
    ov: *const index.View,
    base_n: u32,
    parent: u32,
    node: u32,
) !u32 {
    if (node < base_n) {
        const v = base.?;
        return b.addWithMask(parent, v.name(node), v.flags[node], v.name_mask[node]);
    }
    const oid = node - base_n;
    return b.addWithMask(parent, ov.name(oid), ov.flags[oid], ov.name_mask[oid]);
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

test "readers holding an older Frozen snapshot see immutable overlay slices across appends and slab growth" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{"Documents/seed.txt"});
    defer f.deinit();

    try f.write("Documents/first.txt");
    try f.apply("Documents/first.txt");
    const snap1 = try f.delta.freeze(t.allocator);
    defer snap1.destroy(t.allocator);
    const snap1_count = snap1.overlay.count();
    const snap1_names_ptr = snap1.overlay.names.ptr;

    // Append more entries to the same slab and freeze again.
    try f.write("Documents/second.txt");
    try f.apply("Documents/second.txt");
    const snap2 = try f.delta.freeze(t.allocator);
    defer snap2.destroy(t.allocator);

    // Same slab shared without copying; prefix lengths differ.
    try t.expectEqual(snap1_names_ptr, snap2.overlay.names.ptr);
    try t.expectEqual(snap1_count, snap1.overlay.count());
    try t.expect(snap2.overlay.count() > snap1_count);
    // Unchanged ghost list is shared across freezes.
    try t.expectEqual(snap1.overlay_ghost.ptr, snap2.overlay_ghost.ptr);

    // Force a slab growth past initial_overlay_entries while snap1 and snap2 are still held.
    try f.delta.overlay.ensureUnusedCapacity(initial_overlay_entries + 32, 0);
    try f.write("Documents/third.txt");
    try f.apply("Documents/third.txt");
    const snap3 = try f.delta.freeze(t.allocator);
    defer snap3.destroy(t.allocator);
    try t.expect(snap3.overlay.names.ptr != snap1_names_ptr);

    // Older snapshot still resolves only what existed when it was frozen.
    const l1: Layers = .{
        .base = f.base.view(),
        .base_dead = snap1.base_dead,
        .overlay = snap1.overlay,
        .overlay_dead = snap1.overlay_dead,
        .overlay_ghost = snap1.overlay_ghost,
    };
    var hits: [8]search_mod.Hit = undefined;
    var buf: [256]u8 = undefined;
    try t.expect(l1.search("first.txt", &hits) >= 1);
    try t.expectEqualStrings("Documents/first.txt", l1.relativePath(hits[0].id, &buf).?);
    try t.expectEqual(@as(usize, 0), l1.search("second.txt", &hits));
    try t.expectEqual(@as(usize, 0), l1.search("third.txt", &hits));

    const l3: Layers = .{
        .base = f.base.view(),
        .base_dead = snap3.base_dead,
        .overlay = snap3.overlay,
        .overlay_dead = snap3.overlay_dead,
        .overlay_ghost = snap3.overlay_ghost,
    };
    try t.expect(l3.search("third.txt", &hits) >= 1);
    try t.expectEqualStrings("Documents/third.txt", l3.relativePath(hits[0].id, &buf).?);

    // Verify concurrent reader threads see immutable slices while updater appends and freezes.
    const ReaderCtx = struct {
        base: index.View,
        snap: *Frozen,
        ok: std.atomic.Value(bool) = .init(true),
        ready: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            ctx.ready.store(true, .release);
            const l: Layers = .{
                .base = ctx.base,
                .base_dead = ctx.snap.base_dead,
                .overlay = ctx.snap.overlay,
                .overlay_dead = ctx.snap.overlay_dead,
                .overlay_ghost = ctx.snap.overlay_ghost,
            };
            var local_hits: [8]search_mod.Hit = undefined;
            var local_buf: [256]u8 = undefined;
            while (!ctx.done.load(.acquire)) {
                const n1 = l.search("first.txt", &local_hits);
                const n2 = l.search("concurrent-", &local_hits);
                if (n1 == 0 or n2 != 0) {
                    ctx.ok.store(false, .release);
                    return;
                }
                const p = l.relativePath(local_hits[0].id, &local_buf) orelse {
                    ctx.ok.store(false, .release);
                    return;
                };
                if (!std.mem.eql(u8, p, "Documents/first.txt")) {
                    ctx.ok.store(false, .release);
                    return;
                }
            }
        }
    };
    var reader_ctx: ReaderCtx = .{ .base = f.base.view(), .snap = snap1 };
    const th = try std.Thread.spawn(.{}, ReaderCtx.run, .{&reader_ctx});
    while (!reader_ctx.ready.load(.acquire)) std.Thread.yield() catch {};

    var cname_buf: [32]u8 = undefined;
    for (0..64) |i| {
        const cname = try std.fmt.bufPrint(&cname_buf, "concurrent-{d}.txt", .{i});
        _ = try f.delta.overlay.add(no_parent, cname, .{});
        const next_snap = try f.delta.freeze(t.allocator);
        next_snap.destroy(t.allocator);
    }
    reader_ctx.done.store(true, .release);
    th.join();
    try t.expect(reader_ctx.ok.load(.acquire));
}

test "baseChild builds CSR child index lazily once on first base lookup" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{
        "dirA/one.txt",
        "dirA/two.txt",
        "dirB/sub/three.txt",
        "root.txt",
    });
    defer f.deinit();

    try t.expect(f.delta.base_children == null);
    const bv = f.base.view();
    const dir_a = (try f.delta.baseChild(&bv, no_parent, "dirA")).?;
    try t.expect(f.delta.base_children != null);
    const offsets_ptr = f.delta.base_children.?.offsets.ptr;

    const two = (try f.delta.baseChild(&bv, dir_a, "two.txt")).?;
    try t.expectEqualStrings("two.txt", bv.name(two));
    try t.expect((try f.delta.baseChild(&bv, dir_a, "missing.txt")) == null);
    // Subsequent lookups reuse the same CSR index without rebuilding.
    try t.expectEqual(offsets_ptr, f.delta.base_children.?.offsets.ptr);
}

test "compaction matches fresh scan paths and masks while grouping overlay children under their parents" {
    var f: Fixture = .{ .tmp = undefined };
    try f.init(&.{
        "Alpha/a1.txt",
        "Alpha/a2.txt",
        "Beta/b1.txt",
        "Beta/sub/s1.txt",
        "root.txt",
    });
    defer f.deinit();

    try f.write("Alpha/a3-overlay.txt");
    try f.write("Beta/sub/s2-overlay.txt");
    try f.write("Gamma/g1-overlay.txt");
    try f.tmp.dir.deleteFile(t.io, "Alpha/a2.txt");
    for ([_][]const u8{
        "Alpha/a3-overlay.txt",
        "Beta/sub/s2-overlay.txt",
        "Gamma/g1-overlay.txt",
        "Alpha/a2.txt",
    }) |p| try f.apply(p);

    const base_v = f.base.view();
    var merged = try compact(t.allocator, &base_v, &f.delta);
    defer merged.deinit();
    const mv = merged.view();

    var fresh = index.Builder.init(t.allocator);
    defer fresh.deinit();
    try scan_mod.scan(&fresh, f.root, .{});
    const fv = fresh.view();

    try t.expectEqual(fv.count(), mv.count());
    try t.expectEqualStrings(fv.root, mv.root);

    const EntryInfo = struct { path_mask: u32, name_mask: u32, dir: bool, depth: u8 };
    var want: std.StringHashMapUnmanaged(EntryInfo) = .empty;
    defer want.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    for (0..fv.count()) |i| {
        const id: u32 = @intCast(i);
        const p = fv.relativePath(id, &buf).?;
        try want.put(t.allocator, try arena.allocator().dupe(u8, p), .{
            .path_mask = fv.path_mask[i],
            .name_mask = fv.name_mask[i],
            .dir = fv.flags[i].dir,
            .depth = fv.depth[i],
        });
    }

    // Verify identical relative paths, masks, flags, depth, and parent < child.
    // Also verify every parent's children form a single contiguous run.
    var finished_parents: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer finished_parents.deinit(t.allocator);
    var prev_parent: ?u32 = null;
    for (0..mv.count()) |i| {
        const id: u32 = @intCast(i);
        const p = mv.relativePath(id, &buf).?;
        const expected = want.get(p) orelse return error.TestUnexpectedResult;
        try t.expectEqual(expected.path_mask, mv.path_mask[i]);
        try t.expectEqual(expected.name_mask, mv.name_mask[i]);
        try t.expectEqual(expected.dir, mv.flags[i].dir);
        try t.expectEqual(expected.depth, mv.depth[i]);

        const parent = mv.parent[i];
        try t.expect(parent == no_parent or parent < id);
        if (prev_parent) |prev| {
            if (prev != parent) {
                try finished_parents.put(t.allocator, prev, {});
                try t.expect(!finished_parents.contains(parent));
            }
        }
        prev_parent = parent;
    }
}

test "4096 incremental overlay freezes allocate linearly instead of copying O(C^2)" {
    const CountingAllocator = struct {
        child: std.mem.Allocator,
        total_bytes: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.total_bytes += len;
            return ptr;
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
            if (ok and new_len > memory.len) self.total_bytes += new_len - memory.len;
            return ok;
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            if (new_len > memory.len) self.total_bytes += new_len - memory.len;
            return ptr;
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    var counter: CountingAllocator = .{ .child = t.allocator };
    const alloc = counter.allocator();

    var d = try Delta.init(alloc, "/tmp/bench");
    defer d.deinit();

    var name_buf: [32]u8 = undefined;
    for (0..compact_after) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "file-{d}.txt", .{i});
        _ = try d.overlay.add(no_parent, name, .{});
        const frozen = try d.freeze(alloc);
        try t.expectEqual(@as(u32, @intCast(i + 1)), frozen.overlay.count());
        frozen.destroy(alloc);
    }

    // One pre-sized slab across all 4,096 incremental appends + freezes.
    try t.expectEqual(@as(u32, 1), d.overlay.slab_allocs);
    // O(C^2) copying over 4,096 entries would allocate > 200 MB; linear stays well under 2 MB.
    try t.expect(counter.total_bytes < 2 * 1024 * 1024);
}
