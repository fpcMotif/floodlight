//! The file index: a flat, struct-of-arrays table of names with parent links,
//! written once and memory-mapped read-only.
//!
//! Storing each name once with a parent id, rather than each full path,
//! keeps a million-entry home folder near 37 MB instead of 90. Mapping the
//! file read-only means those pages are clean: macOS can drop them under
//! pressure and fault them back from disk, so the index never counts as
//! dirty memory the way a heap-built table does.

const std = @import("std");
const sys = @import("sys.zig");
const mask = @import("mask.zig");
const assert = std.debug.assert;

pub const no_parent: u32 = std.math.maxInt(u32);
pub const max_path_depth: u32 = 1024;

pub const Flags = bitpack struct(u8) {
    dir: bool = false,
    // Version-2 files written before this field went away set bit 1 for a
    // symlink. Nothing reads it, and leaving it unnamed keeps them readable.
    _pad: u7 = 0,
};

const magic = "FLIX".*;
const version: u32 = 2;
/// Sixteen so every section starts on a vector-load boundary.
const section_align = 16;

const Header = extern struct {
    magic: [4]u8,
    version: u32,
    count: u32,
    root_len: u32,
    names_len: u64,
    off_path_mask: u64,
    off_name_mask: u64,
    off_parent: u64,
    off_name_off: u64,
    off_name_len: u64,
    off_flags: u64,
    off_depth: u64,
    off_names: u64,
    off_root: u64,
    total: u64,
};

comptime {
    assert(@sizeOf(Flags) == 1);
    assert(@sizeOf(Header) == 104);
    assert(@alignOf(Header) == 8);
    assert(std.meta.hasUniqueRepresentation(Header));
    assert(section_align >= @alignOf(Header));
}

/// Read-only access to an index, whether it lives in a mapping or in a
/// builder's buffers. Search code only ever sees this.
pub const View = struct {
    path_mask: []const u32,
    name_mask: []const u32,
    parent: []const u32,
    name_off: []const u32,
    name_len: []const u16,
    flags: []const Flags,
    /// Path components above the entry, saturating at 255. Stored so ranking
    /// never walks a parent chain per candidate.
    depth: []const u8,
    names: []const u8,
    root: []const u8,

    pub fn count(v: *const View) u32 {
        assert(v.parent.len <= no_parent);
        assert(v.flags.len == v.parent.len);
        return @intCast(v.parent.len);
    }

    pub fn name(v: *const View, id: u32) []const u8 {
        if (id >= v.name_off.len or id >= v.name_len.len) return "";
        const off: usize = v.name_off[id];
        const len: usize = v.name_len[id];
        if (off > v.names.len or len > v.names.len - off) return "";
        return v.names[off..][0..len];
    }

    /// Writes the root-relative path into the tail of `buf` and returns it.
    /// Built back to front so it needs no second pass and no allocation.
    pub fn relativePath(v: *const View, id: u32, buf: []u8) ?[]const u8 {
        if (id != no_parent and id >= v.parent.len) return null;
        var end = buf.len;
        var cur = id;
        var first = true;
        for (0..max_path_depth) |_| {
            if (cur == no_parent) break;
            const n = v.name(cur);
            if (cur >= v.name_len.len or n.len != v.name_len[cur]) return null;
            const need = n.len + @intFromBool(!first);
            if (need > end) return null;
            if (!first) {
                end -= 1;
                buf[end] = '/';
            }
            end -= n.len;
            @memcpy(buf[end..][0..n.len], n);
            first = false;
            const p = v.parent[cur];
            if (p != no_parent and p >= cur) return null;
            cur = p;
        } else return null;
        assert(end <= buf.len);
        assert(cur == no_parent);
        return buf[end..];
    }
};

pub const Builder = struct {
    gpa: std.mem.Allocator,
    path_mask: std.ArrayList(u32) = .empty,
    name_mask: std.ArrayList(u32) = .empty,
    parent: std.ArrayList(u32) = .empty,
    name_off: std.ArrayList(u32) = .empty,
    name_len: std.ArrayList(u16) = .empty,
    flags: std.ArrayList(Flags) = .empty,
    depth: std.ArrayList(u8) = .empty,
    names: std.ArrayList(u8) = .empty,
    root: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Builder) void {
        b.path_mask.deinit(b.gpa);
        b.name_mask.deinit(b.gpa);
        b.parent.deinit(b.gpa);
        b.name_off.deinit(b.gpa);
        b.name_len.deinit(b.gpa);
        b.flags.deinit(b.gpa);
        b.depth.deinit(b.gpa);
        b.names.deinit(b.gpa);
        b.root.deinit(b.gpa);
    }

    pub fn setRoot(b: *Builder, root: []const u8) !void {
        if (root.len > std.math.maxInt(u32)) return error.NameTooLong;
        b.root.clearRetainingCapacity();
        try b.root.appendSlice(b.gpa, root);
    }

    pub fn count(b: *const Builder) u32 {
        return @intCast(b.parent.items.len);
    }

    /// Pre-allocates all 8 backing arrays so steady-state rebuilds avoid
    /// reallocation churn when entry and name counts stay within capacity.
    pub fn reserve(b: *Builder, entries: usize, names_bytes: usize) !void {
        assert(b.path_mask.items.len == b.parent.items.len);
        try b.path_mask.ensureTotalCapacity(b.gpa, entries);
        try b.name_mask.ensureTotalCapacity(b.gpa, entries);
        try b.parent.ensureTotalCapacity(b.gpa, entries);
        try b.name_off.ensureTotalCapacity(b.gpa, entries);
        try b.name_len.ensureTotalCapacity(b.gpa, entries);
        try b.flags.ensureTotalCapacity(b.gpa, entries);
        try b.depth.ensureTotalCapacity(b.gpa, entries);
        try b.names.ensureTotalCapacity(b.gpa, names_bytes);
        assert(b.parent.capacity >= entries);
        assert(b.names.capacity >= names_bytes);
    }

    pub fn add(b: *Builder, parent: u32, entry_name: []const u8, flags: Flags) !u32 {
        if (entry_name.len > std.math.maxInt(u16)) return error.NameTooLong;
        if (std.mem.indexOfScalar(u8, entry_name, '/') != null) return error.InvalidName;
        return b.addScanned(parent, entry_name, flags);
    }

    /// Internal fast path for kernel-returned directory entry names that cannot
    /// contain '/'. External callers and tests should use `add`.
    pub fn addScanned(b: *Builder, parent: u32, entry_name: []const u8, flags: Flags) !u32 {
        assert(b.path_mask.items.len == b.parent.items.len);
        assert(std.mem.indexOfScalar(u8, entry_name, '/') == null);
        if (entry_name.len > std.math.maxInt(u16)) return error.NameTooLong;
        if (entry_name.len > std.math.maxInt(u32) - b.names.items.len) return error.IndexTooLarge;
        const id = b.count();
        if (id == no_parent) return error.IndexTooLarge;
        if (parent != no_parent and parent >= id) return error.CorruptIndex;
        const nm = mask.of(entry_name);
        const inherited = if (parent == no_parent) 0 else b.path_mask.items[parent];
        try b.path_mask.append(b.gpa, nm | inherited);
        try b.name_mask.append(b.gpa, nm);
        try b.parent.append(b.gpa, parent);
        try b.name_off.append(b.gpa, @intCast(b.names.items.len));
        try b.name_len.append(b.gpa, @intCast(entry_name.len));
        try b.flags.append(b.gpa, flags);
        const up: u8 = if (parent == no_parent) 0 else b.depth.items[parent];
        try b.depth.append(b.gpa, up +| 1);
        try b.names.appendSlice(b.gpa, entry_name);
        assert(b.count() == id + 1);
        return id;
    }

    /// Bulk-merges entries `[start..end)` from `src` under `dest_parent`,
    /// remapping `parent`, `name_off`, `path_mask`, and `depth` in place while
    /// preserving parent-first ordering and subtree scan-order locality.
    pub fn appendSubtree(
        b: *Builder,
        dest_parent: u32,
        src: *const Builder,
        start: u32,
        end: u32,
    ) !void {
        assert(b.path_mask.items.len == b.parent.items.len);
        assert(src.path_mask.items.len == src.parent.items.len);
        assert(start <= end);
        assert(end <= src.count());
        if (start == end) return;

        const dest_base = b.count();
        if (dest_parent != no_parent and dest_parent >= dest_base) return error.CorruptIndex;

        const span_len: usize = end - start;
        if (span_len > @as(usize, no_parent) - dest_base) return error.IndexTooLarge;

        const src_names_start: usize = src.name_off.items[start];
        const last = end - 1;
        const src_names_end: usize = @as(usize, src.name_off.items[last]) + src.name_len.items[last];
        assert(src_names_start <= src_names_end);
        assert(src_names_end <= src.names.items.len);
        const names_span = src.names.items[src_names_start..src_names_end];

        const dest_names_base = b.names.items.len;
        if (names_span.len > std.math.maxInt(u32) - dest_names_base) return error.IndexTooLarge;

        try b.reserve(dest_base + span_len, dest_names_base + names_span.len);

        const parent_mask: u32 = if (dest_parent == no_parent) 0 else b.path_mask.items[dest_parent];
        const parent_depth: u8 = if (dest_parent == no_parent) 0 else b.depth.items[dest_parent];

        const dst_path_mask = b.path_mask.addManyAsSliceAssumeCapacity(span_len);
        for (dst_path_mask, src.path_mask.items[start..end]) |*dst, m| {
            dst.* = m | parent_mask;
        }

        b.name_mask.appendSliceAssumeCapacity(src.name_mask.items[start..end]);

        const dst_parent = b.parent.addManyAsSliceAssumeCapacity(span_len);
        for (dst_parent, src.parent.items[start..end], 0..) |*dst, p, i| {
            if (p == no_parent) {
                dst.* = dest_parent;
            } else {
                assert(p >= start and p - start < i);
                dst.* = dest_base + (p - start);
            }
        }

        const dst_name_off = b.name_off.addManyAsSliceAssumeCapacity(span_len);
        for (dst_name_off, src.name_off.items[start..end]) |*dst, o| {
            assert(o >= src_names_start);
            dst.* = @intCast(dest_names_base + (o - src_names_start));
        }

        b.name_len.appendSliceAssumeCapacity(src.name_len.items[start..end]);
        b.flags.appendSliceAssumeCapacity(src.flags.items[start..end]);

        const dst_depth = b.depth.addManyAsSliceAssumeCapacity(span_len);
        for (dst_depth, src.depth.items[start..end]) |*dst, d| {
            dst.* = parent_depth +| d;
        }

        b.names.appendSliceAssumeCapacity(names_span);
        assert(b.count() == dest_base + span_len);
    }

    pub fn isDir(b: *const Builder, id: u32) bool {
        assert(id < b.flags.items.len);
        assert(b.flags.items.len == b.parent.items.len);
        return b.flags.items[id].dir;
    }

    pub fn name(b: *const Builder, id: u32) []const u8 {
        const v = b.view();
        return v.name(id);
    }

    pub fn view(b: *const Builder) View {
        return .{
            .path_mask = b.path_mask.items,
            .name_mask = b.name_mask.items,
            .parent = b.parent.items,
            .name_off = b.name_off.items,
            .name_len = b.name_len.items,
            .flags = b.flags.items,
            .depth = b.depth.items,
            .names = b.names.items,
            .root = b.root.items,
        };
    }

    /// Writes to `path` through a temporary sibling and a rename, so a reader
    /// mapping the old index never sees a half-written one.
    pub fn writeFile(b: *const Builder, dir: sys.fd_t, path: []const u8) !void {
        var tmp_buf: [std.posix.PATH_MAX]u8 = undefined;
        const tmp = try tempPath(&tmp_buf, path);

        const fd = try sys.openat(dir, tmp, .create);
        errdefer sys.unlinkat(dir, tmp);
        {
            defer sys.close(fd);

            try b.writeTo(fd);
        }
        try sys.renameat(dir, tmp, path);
    }

    /// Sizes the file first, then writes each section at its offset. The
    /// alignment padding between sections is never written: `ftruncate`
    /// already reads back as zeros there.
    fn writeTo(b: *const Builder, fd: sys.fd_t) !void {
        const n: u64 = b.count();
        var off: u64 = std.mem.alignForward(u64, @sizeOf(Header), section_align);
        var h: Header = std.mem.zeroes(Header);
        h.magic = magic;
        h.version = version;
        h.count = @intCast(n);
        h.root_len = @intCast(b.root.items.len);
        h.names_len = b.names.items.len;
        h.off_path_mask = take(&off, n * 4);
        h.off_name_mask = take(&off, n * 4);
        h.off_parent = take(&off, n * 4);
        h.off_name_off = take(&off, n * 4);
        h.off_name_len = take(&off, n * 2);
        h.off_flags = take(&off, n);
        h.off_depth = take(&off, n);
        h.off_names = take(&off, b.names.items.len);
        h.off_root = take(&off, b.root.items.len);
        h.total = off;
        assert(h.version == version);
        assert(h.total >= @sizeOf(Header));

        try sys.ftruncate(fd, h.total);
        try sys.pwriteAll(fd, std.mem.asBytes(&h), 0);
        try sys.pwriteAll(fd, std.mem.sliceAsBytes(b.path_mask.items), h.off_path_mask);
        try sys.pwriteAll(fd, std.mem.sliceAsBytes(b.name_mask.items), h.off_name_mask);
        try sys.pwriteAll(fd, std.mem.sliceAsBytes(b.parent.items), h.off_parent);
        try sys.pwriteAll(fd, std.mem.sliceAsBytes(b.name_off.items), h.off_name_off);
        try sys.pwriteAll(fd, std.mem.sliceAsBytes(b.name_len.items), h.off_name_len);
        try sys.pwriteAll(fd, std.mem.sliceAsBytes(b.flags.items), h.off_flags);
        try sys.pwriteAll(fd, b.depth.items, h.off_depth);
        try sys.pwriteAll(fd, b.names.items, h.off_names);
        try sys.pwriteAll(fd, b.root.items, h.off_root);
    }
};

var temp_seq: std.atomic.Value(u32) = .init(0);

fn tempPath(buf: []u8, path: []const u8) ![]const u8 {
    const seq = temp_seq.fetchAdd(1, .monotonic);
    return std.fmt.bufPrint(buf, "{s}.{d}.{d}.tmp", .{ path, sys.pid(), seq });
}

fn take(off: *u64, len: u64) u64 {
    const at = off.*;
    off.* = std.mem.alignForward(u64, at + len, section_align);
    return at;
}

/// An index file mapped read-only. Opening costs one `mmap`; nothing is read
/// until a search touches it.
pub const Mapped = struct {
    bytes: []align(std.heap.page_size_min) const u8,
    view: View,

    pub fn open(dir: sys.fd_t, path: []const u8) !Mapped {
        const fd = try sys.openat(dir, path, .read);
        defer sys.close(fd);

        const raw_len = try sys.size(fd);
        if (raw_len < @sizeOf(Header)) return error.CorruptIndex;
        const len = std.math.cast(usize, raw_len) orelse return error.CorruptIndex;

        const bytes = try sys.mmapRead(fd, len);
        errdefer sys.munmap(bytes);

        const parsed = try parse(bytes);
        assert(parsed.parent.len <= no_parent);
        assert(bytes.len >= @sizeOf(Header));
        return .{ .bytes = bytes, .view = parsed };
    }

    pub fn adviseWillNeed(m: Mapped, page_aligned_start: usize, len: usize) void {
        assert(std.mem.isAligned(page_aligned_start, std.heap.pageSize()));
        assert(page_aligned_start < m.bytes.len);
        const end = @min(m.bytes.len, page_aligned_start + len);
        assert(end > page_aligned_start);
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(@constCast(m.bytes.ptr + page_aligned_start)));
        std.posix.madvise(ptr, end - page_aligned_start, std.posix.MADV.WILLNEED) catch {};
    }

    pub fn close(m: *Mapped) void {
        sys.munmap(m.bytes);
        m.* = undefined;
    }
};

fn parse(bytes: []align(std.heap.page_size_min) const u8) !View {
    assert(bytes.len >= @sizeOf(Header));
    const h: *const Header = @ptrCast(bytes.ptr);
    if (!std.mem.eql(u8, &h.magic, &magic) or h.version != version) return error.CorruptIndex;
    if (h.total < @sizeOf(Header) or h.total > bytes.len) return error.CorruptIndex;
    if (h.count == no_parent) return error.CorruptIndex;
    const n: usize = h.count;
    const out: View = .{
        .path_mask = try section(u32, bytes, h.off_path_mask, n),
        .name_mask = try section(u32, bytes, h.off_name_mask, n),
        .parent = try section(u32, bytes, h.off_parent, n),
        .name_off = try section(u32, bytes, h.off_name_off, n),
        .name_len = try section(u16, bytes, h.off_name_len, n),
        .flags = try section(Flags, bytes, h.off_flags, n),
        .depth = try section(u8, bytes, h.off_depth, n),
        .names = try section(u8, bytes, h.off_names, h.names_len),
        .root = try section(u8, bytes, h.off_root, h.root_len),
    };
    assert(out.parent.len == n);
    assert(out.flags.len == n);
    return out;
}

fn section(comptime T: type, bytes: []const u8, off: u64, n: u64) ![]const T {
    const count_usize = std.math.cast(usize, n) orelse return error.CorruptIndex;
    const off_usize = std.math.cast(usize, off) orelse return error.CorruptIndex;
    const byte_len = std.math.mul(usize, count_usize, @sizeOf(T)) catch return error.CorruptIndex;
    const end = std.math.add(usize, off_usize, byte_len) catch return error.CorruptIndex;
    if (off_usize % section_align != 0 or end > bytes.len) return error.CorruptIndex;
    const ptr: [*]const T = @ptrCast(@alignCast(bytes.ptr + off_usize));
    return ptr[0..count_usize];
}

pub fn synthesize(gpa: std.mem.Allocator, root: []const u8, want: u32) !Builder {
    var b = Builder.init(gpa);
    errdefer b.deinit();
    try b.setRoot(root);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    const words = [_][]const u8{
        "readme",  "notes",  "budget", "report", "invoice", "photo",  "main",   "index",
        "config",  "test",   "draft",  "final",  "backup",  "music",  "album",  "track",
        "project", "source", "lib",    "util",   "server",  "client", "design", "mock",
        "tax",     "2024",   "2025",   "q3",     "meeting", "resume", "letter", "scan",
    };
    const exts = [_][]const u8{
        ".md", ".txt", ".pdf", ".png", ".jpg", ".swift", ".zig", ".json", ".xlsx", "",
    };

    var dirs: std.ArrayList(u32) = .empty;
    defer dirs.deinit(gpa);

    var name_buf: [96]u8 = undefined;
    for (0..want) |_| {
        const parent = if (dirs.items.len == 0 or r.uintLessThan(u32, 16) == 0)
            no_parent
        else
            dirs.items[r.uintLessThan(usize, dirs.items.len)];
        const is_dir = r.uintLessThan(u32, 10) == 0;
        const w1 = words[r.uintLessThan(usize, words.len)];
        const w2 = words[r.uintLessThan(usize, words.len)];
        const ext = if (is_dir) "" else exts[r.uintLessThan(usize, exts.len)];
        const sep: []const u8 = switch (r.uintLessThan(u32, 3)) {
            0 => "-",
            1 => "_",
            else => "",
        };
        const nm = try std.fmt.bufPrint(
            &name_buf,
            "{s}{s}{s}{d}{s}",
            .{ w1, sep, w2, r.uintLessThan(u32, 1000), ext },
        );
        const id = try b.add(parent, nm, .{ .dir = is_dir });
        if (is_dir) try dirs.append(gpa, id);
    }
    assert(b.count() == want);
    return b;
}

pub const SyntheticOrder = enum { scan, scattered };

pub fn writeSynthetic(
    gpa: std.mem.Allocator,
    path: []const u8,
    root: []const u8,
    want: u32,
    order: SyntheticOrder,
) !u32 {
    var generated = try synthesize(gpa, root, want);
    defer generated.deinit();
    if (order == .scattered) {
        try generated.writeFile(sys.cwd, path);
        return generated.count();
    }
    var b = try inScanOrder(gpa, &generated.view());
    defer b.deinit();
    try b.writeFile(sys.cwd, path);
    return b.count();
}

pub fn inScanOrder(gpa: std.mem.Allocator, src: *const View) !Builder {
    const n = src.count();
    var dst = Builder.init(gpa);
    errdefer dst.deinit();
    try dst.setRoot(src.root);

    const first = try gpa.alloc(u32, n);
    defer gpa.free(first);
    const next = try gpa.alloc(u32, n);
    defer gpa.free(next);
    const renamed = try gpa.alloc(u32, n);
    defer gpa.free(renamed);

    @memset(first, no_parent);
    var roots: u32 = no_parent;
    var id = n;
    while (id > 0) {
        id -= 1;
        const head = if (src.parent[id] == no_parent) &roots else &first[src.parent[id]];
        next[id] = head.*;
        head.* = id;
    }

    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(gpa);
    try stack.append(gpa, try addChildren(src, &dst, roots, no_parent, next, renamed));
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        var c = top.*;
        while (c != no_parent and !src.flags[c].dir) c = next[c];
        if (c == no_parent) {
            _ = stack.pop();
            continue;
        }
        top.* = next[c];
        try stack.append(gpa, try addChildren(src, &dst, first[c], renamed[c], next, renamed));
    }
    assert(dst.count() == n);
    assert(stack.items.len == 0);
    return dst;
}

fn addChildren(
    src: *const View,
    dst: *Builder,
    head: u32,
    parent: u32,
    next: []const u32,
    renamed: []u32,
) !u32 {
    assert(next.len == src.count());
    assert(renamed.len == src.count());
    var c = head;
    while (c != no_parent) : (c = next[c]) {
        assert(c < src.count());
        renamed[c] = try dst.add(parent, src.name(c), src.flags[c]);
    }
    return head;
}

const t = std.testing;

test "relative path walks parents" {
    var b = Builder.init(t.allocator);
    defer b.deinit();
    const docs = try b.add(no_parent, "Documents", .{ .dir = true });
    const tax = try b.add(docs, "tax", .{ .dir = true });
    const f = try b.add(tax, "2025.pdf", .{});
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("Documents/tax/2025.pdf", b.view().relativePath(f, &buf).?);
    try t.expect(b.view().path_mask[f] & mask.of("doc") == mask.of("doc"));
    try t.expect(b.view().name_mask[f] & mask.of("doc") != mask.of("doc"));
}

test "round trip through a mapped file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var b = Builder.init(t.allocator);
    defer b.deinit();
    try b.setRoot("/Users/me");
    const a = try b.add(no_parent, "a", .{ .dir = true });
    _ = try b.add(a, "hello.txt", .{});
    try b.writeFile(tmp.dir.handle, "idx");

    var m = try Mapped.open(tmp.dir.handle, "idx");
    defer m.close();
    try t.expectEqual(@as(u32, 2), m.view.count());
    try t.expectEqualStrings("/Users/me", m.view.root);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("a/hello.txt", m.view.relativePath(1, &buf).?);
    try t.expect(m.view.flags[0].dir);
}

test "every write gets its own temp file beside the index" {
    var a_buf: [64]u8 = undefined;
    var b_buf: [64]u8 = undefined;
    const a = try tempPath(&a_buf, "dir/idx");
    const b = try tempPath(&b_buf, "dir/idx");
    try t.expect(!std.mem.eql(u8, a, b));
    for ([_][]const u8{ a, b }) |p| {
        try t.expectStringStartsWith(p, "dir/idx.");
        try t.expectStringEndsWith(p, ".tmp");
    }
}

test "rejects a truncated file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad", .data = "FLIX" ++ @as([200]u8, @splat(0)) });
    try t.expectError(error.CorruptIndex, Mapped.open(tmp.dir.handle, "bad"));
}

test "rejects corrupt header counts and section offsets without overflowing" {
    var raw: [4096]u8 align(std.heap.page_size_min) = @splat(0);
    var h: Header = .{
        .magic = magic,
        .version = version,
        .count = std.math.maxInt(u32),
        .root_len = 0,
        .names_len = std.math.maxInt(u64) - 15,
        .off_path_mask = section_align,
        .off_name_mask = section_align,
        .off_parent = section_align,
        .off_name_off = section_align,
        .off_name_len = section_align,
        .off_flags = section_align,
        .off_depth = section_align,
        .off_names = 4096,
        .off_root = section_align,
        .total = @sizeOf(Header),
    };
    @memcpy(raw[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try t.expectError(error.CorruptIndex, parse(&raw));

    h.count = 1;
    h.names_len = 0;
    h.total = @sizeOf(Header) - 1;
    @memcpy(raw[0..@sizeOf(Header)], std.mem.asBytes(&h));
    try t.expectError(error.CorruptIndex, parse(&raw));
}

test "bounds checks corrupt View names and parent links" {
    const masks = [_]u32{ 0, 0 };
    const parents = [_]u32{ 0, 0 };
    const offs = [_]u32{ 100, 0 };
    const lens = [_]u16{ 4, 8 };
    const fl = [_]Flags{ .{}, .{} };
    const depths = [_]u8{ 1, 2 };
    const v: View = .{
        .path_mask = &masks,
        .name_mask = &masks,
        .parent = &parents,
        .name_off = &offs,
        .name_len = &lens,
        .flags = &fl,
        .depth = &depths,
        .names = "ok",
        .root = "",
    };
    try t.expectEqualStrings("", v.name(0));
    try t.expectEqualStrings("", v.name(1));
    try t.expectEqualStrings("", v.name(99));
    var buf: [64]u8 = undefined;
    try t.expect(v.relativePath(0, &buf) == null);
    try t.expect(v.relativePath(1, &buf) == null);
    try t.expect(v.relativePath(99, &buf) == null);

    var b = Builder.init(t.allocator);
    defer b.deinit();
    try t.expectError(error.CorruptIndex, b.add(0, "self", .{}));
}

test "synthesize and writeSynthetic build a deterministic mappable index" {
    var b = try synthesize(t.allocator, "/Users/synthetic", 200);
    defer b.deinit();
    try t.expectEqual(@as(u32, 200), b.count());
    try t.expectEqualStrings("/Users/synthetic", b.view().root);
    try t.expect(b.view().name(0).len > 0);

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];
    const path = try std.fs.path.join(t.allocator, &.{ root, "synth.flix" });
    defer t.allocator.free(path);

    const written = try writeSynthetic(t.allocator, path, "/Users/synthetic", 200, .scan);
    try t.expectEqual(@as(u32, 200), written);

    var m = try Mapped.open(sys.cwd, path);
    defer m.close();
    try t.expectEqual(@as(u32, 200), m.view.count());
    try t.expectEqualStrings("/Users/synthetic", m.view.root);
}

test "inScanOrder keeps every path and writes each folder's children together" {
    var b = try synthesize(t.allocator, "/Users/synthetic", 3000);
    defer b.deinit();
    var s = try inScanOrder(t.allocator, &b.view());
    defer s.deinit();
    const before = b.view();
    const after = s.view();
    try t.expectEqual(before.count(), after.count());
    try t.expectEqualStrings(before.root, after.root);

    var want: std.ArrayList([]const u8) = .empty;
    defer {
        for (want.items) |p| t.allocator.free(p);
        want.deinit(t.allocator);
    }
    var got: std.ArrayList([]const u8) = .empty;
    defer {
        for (got.items) |p| t.allocator.free(p);
        got.deinit(t.allocator);
    }
    var buf: [1024]u8 = undefined;
    for (0..before.count()) |i| {
        const id: u32 = @intCast(i);
        try want.append(t.allocator, try t.allocator.dupe(u8, before.relativePath(id, &buf).?));
        try got.append(t.allocator, try t.allocator.dupe(u8, after.relativePath(id, &buf).?));
    }
    const lt = struct {
        fn lt(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lt;
    std.sort.pdq([]const u8, want.items, {}, lt);
    std.sort.pdq([]const u8, got.items, {}, lt);
    for (want.items, got.items) |w, g| try t.expectEqualStrings(w, g);

    var runs: u32 = 0;
    var seen = std.AutoHashMap(u32, void).init(t.allocator);
    defer seen.deinit();
    for (0..after.count()) |i| {
        if (i > 0 and after.parent[i] == after.parent[i - 1]) continue;
        try t.expect(!(try seen.getOrPut(after.parent[i])).found_existing);
        runs += 1;
    }
    try t.expect(runs < after.count());
}

test "Builder.reserve pre-allocates all 8 arrays without reallocating within headroom" {
    var b = Builder.init(t.allocator);
    defer b.deinit();

    try b.reserve(64, 1024);
    try t.expectEqual(@as(u32, 0), b.count());
    try t.expect(b.path_mask.capacity >= 64);
    try t.expect(b.name_mask.capacity >= 64);
    try t.expect(b.parent.capacity >= 64);
    try t.expect(b.name_off.capacity >= 64);
    try t.expect(b.name_len.capacity >= 64);
    try t.expect(b.flags.capacity >= 64);
    try t.expect(b.depth.capacity >= 64);
    try t.expect(b.names.capacity >= 1024);

    const parent_ptr = b.parent.items.ptr;
    const names_ptr = b.names.items.ptr;
    const dir = try b.addScanned(no_parent, "src", .{ .dir = true });
    var name_buf: [32]u8 = undefined;
    for (0..63) |i| {
        const nm = try std.fmt.bufPrint(&name_buf, "file-{d}.zig", .{i});
        _ = try b.addScanned(dir, nm, .{});
    }
    try t.expectEqual(@as(u32, 64), b.count());
    try t.expectEqual(parent_ptr, b.parent.items.ptr);
    try t.expectEqual(names_ptr, b.names.items.ptr);
}

test "Builder.add rejects slashes while addScanned and appendSubtree round-trip through .flix" {
    var b = Builder.init(t.allocator);
    defer b.deinit();
    try b.setRoot("/tmp/root");
    try t.expectError(error.InvalidName, b.add(no_parent, "bad/name", .{}));

    const docs = try b.addScanned(no_parent, "Documents", .{ .dir = true });
    const pics = try b.addScanned(no_parent, "Pictures", .{ .dir = true });

    var worker = Builder.init(t.allocator);
    defer worker.deinit();

    // First span for Documents
    const s0 = worker.count();
    const tax = try worker.addScanned(no_parent, "tax", .{ .dir = true });
    _ = try worker.addScanned(tax, "2025.pdf", .{});
    const e0 = worker.count();

    // Second span for Pictures in the same worker Builder
    const s1 = worker.count();
    _ = try worker.addScanned(no_parent, "beach.png", .{});
    const e1 = worker.count();

    try b.appendSubtree(docs, &worker, s0, e0);
    try b.appendSubtree(pics, &worker, s1, e1);

    try t.expectEqual(@as(u32, 5), b.count());

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try b.writeFile(tmp.dir.handle, "merged.flix");

    var m = try Mapped.open(tmp.dir.handle, "merged.flix");
    defer m.close();
    try t.expectEqual(@as(u32, 5), m.view.count());
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("Documents", m.view.relativePath(0, &buf).?);
    try t.expectEqualStrings("Pictures", m.view.relativePath(1, &buf).?);
    try t.expectEqualStrings("Documents/tax", m.view.relativePath(2, &buf).?);
    try t.expectEqualStrings("Documents/tax/2025.pdf", m.view.relativePath(3, &buf).?);
    try t.expectEqualStrings("Pictures/beach.png", m.view.relativePath(4, &buf).?);
    try t.expectEqual(@as(u8, 3), m.view.depth[3]);
    try t.expectEqual(@as(u8, 2), m.view.depth[4]);
    try t.expect(m.view.path_mask[3] & mask.of("doc") == mask.of("doc"));
    try t.expect(m.view.path_mask[4] & mask.of("pic") == mask.of("pic"));
}
