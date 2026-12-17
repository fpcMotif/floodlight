//! One query over a View: mask prefilter, score, keep the best `k`.
//!
//! Nothing here allocates. The query, the top-k heap, and the path scratch
//! all live on the caller's stack, so a keystroke leaves no heap behind and
//! the steady-state memory of searching is zero.

const std = @import("std");
const builtin = @import("builtin");
const index = @import("index.zig");
const mask = @import("mask.zig");
const match = @import("match.zig");
const assert = std.debug.assert;

const Qos = if (builtin.os.tag == .macos) struct {
    class: c_uint,
    rel: c_int,

    extern "c" fn pthread_self() ?*anyopaque;
    extern "c" fn pthread_get_qos_class_np(
        thread: ?*anyopaque,
        qos_class: *c_uint,
        relative_priority: *c_int,
    ) c_int;
    extern "c" fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;

    fn current() ?Qos {
        var q: Qos = .{ .class = 0, .rel = 0 };
        if (pthread_get_qos_class_np(pthread_self(), &q.class, &q.rel) != 0) return null;
        return q;
    }

    fn apply(q: ?Qos) void {
        if (q) |v| if (v.class != 0) {
            _ = pthread_set_qos_class_self_np(v.class, v.rel);
        };
    }
} else struct {
    fn current() ?@This() {
        return null;
    }
    fn apply(_: ?@This()) void {}
};

pub const max_terms = 8;
pub const max_term_len = 64;
pub const max_k = 256;

pub const Hit = extern struct {
    id: u32,
    score: i32,
};

comptime {
    assert(max_terms > 0 and max_terms <= 32);
    assert(max_term_len > 0 and max_term_len <= 255);
    assert(max_k > 0 and max_k <= 1024);
    assert(@sizeOf(Hit) == 8);
    assert(std.meta.hasUniqueRepresentation(Hit));
}

/// Space-separated terms, each of which must match. A term with a `/` is
/// matched against the whole relative path; one without is tried against
/// the name first and the path only if the name misses.
pub const Query = struct {
    terms: [max_terms][max_term_len]u8 = undefined,
    lens: [max_terms]u8 = undefined,
    has_slash: [max_terms]bool = undefined,
    dir_prefix_len: [max_terms]u8 = @splat(0),
    term_mask: [max_terms]u32 = undefined,
    n: u8 = 0,
    path_mask: u32 = 0,
    dir_prefix_mask: u32 = 0,
    last_char_mask: u32 = 0,
    max_slash_count: u8 = 0,
    any_slash: bool = false,
    one_miss_ceiling: i32 = 0,

    pub fn parse(text: []const u8) Query {
        var q: Query = .{};
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        var sum_ub: i32 = 0;
        while (it.next()) |raw| {
            if (q.n == max_terms) break;
            const word = raw[0..@min(raw.len, max_term_len)];
            var slash_count: u8 = 0;
            var last_slash: ?usize = null;
            for (word, 0..) |c, i| {
                q.terms[q.n][i] = std.ascii.toLower(c);
                if (c == '/') {
                    slash_count += 1;
                    last_slash = i;
                }
            }
            q.lens[q.n] = @intCast(word.len);
            const has_slash = last_slash != null;
            q.has_slash[q.n] = has_slash;
            q.any_slash = q.any_slash or has_slash;
            if (last_slash) |ls| {
                q.dir_prefix_len[q.n] = @intCast(ls);
                q.dir_prefix_mask |= mask.of(word[0..ls]);
                if (slash_count > q.max_slash_count) q.max_slash_count = slash_count;
                if (q.n == 0 and ls + 1 < word.len) {
                    q.last_char_mask = mask.of(word[word.len - 1 ..]);
                }
            }
            sum_ub += match.upperBoundAnywhere(word.len);
            q.term_mask[q.n] = mask.of(word);
            q.path_mask |= q.term_mask[q.n];
            q.n += 1;
        }
        if (q.n > 0) {
            var max_miss: i32 = std.math.minInt(i32);
            for (0..q.n) |ti| {
                const len: usize = q.lens[ti];
                const c = sum_ub - match.upperBoundAnywhere(len) + match.upperBoundPathOnly(len) - path_only_penalty;
                if (c > max_miss) max_miss = c;
            }
            q.one_miss_ceiling = max_miss;
        }
        assert(q.n <= max_terms);
        return q;
    }

    pub fn term(q: *const Query, i: usize) []const u8 {
        assert(i < q.n);
        assert(q.lens[i] <= max_term_len);
        return q.terms[i][0..q.lens[i]];
    }

    pub fn dirPrefix(q: *const Query, i: usize) []const u8 {
        assert(i < q.n);
        assert(q.dir_prefix_len[i] <= q.lens[i]);
        return q.terms[i][0..q.dir_prefix_len[i]];
    }
};

/// A bounded min-heap: the root is the worst hit kept, so a new candidate
/// costs one compare to reject and log k to admit.
pub const TopK = struct {
    items: [max_k]Hit = undefined,
    tie: [max_k]u64 = undefined,
    len: usize = 0,
    k: usize,

    pub fn init(k: usize) TopK {
        var out: TopK = undefined;
        out.initInPlace(k);
        return out;
    }

    pub fn initInPlace(h: *TopK, k: usize) void {
        h.len = 0;
        h.k = @min(k, max_k);
        assert(h.k <= max_k);
        assert(h.len <= h.k);
    }

    fn worse(h: *const TopK, a: usize, b: usize) bool {
        assert(a < h.len);
        assert(b < h.len);
        if (h.items[a].score != h.items[b].score) return h.items[a].score < h.items[b].score;
        return h.tie[a] > h.tie[b];
    }

    /// The score a candidate must reach to place, once the heap is full.
    pub fn floor(h: *const TopK) ?i32 {
        return if (h.len == h.k and h.k > 0) h.items[0].score else null;
    }

    /// True when `offer` would keep this candidate.
    fn admits(h: *const TopK, score: i32, tie: u64) bool {
        assert(h.len <= h.k);
        if (h.k == 0) return false;
        if (h.len < h.k) return true;
        return score > h.items[0].score or (score == h.items[0].score and tie < h.tie[0]);
    }

    pub fn offer(h: *TopK, hit: Hit, tie: u64) void {
        assert(h.k <= max_k);
        assert(h.len <= h.k);
        if (h.k == 0) return;
        if (h.len < h.k) {
            h.items[h.len] = hit;
            h.tie[h.len] = tie;
            h.len += 1;
            h.siftUp(h.len - 1);
            return;
        }
        const root = h.items[0];
        if (hit.score < root.score or (hit.score == root.score and tie >= h.tie[0])) return;
        h.items[0] = hit;
        h.tie[0] = tie;
        h.siftDown(0);
    }

    fn swap(h: *TopK, a: usize, b: usize) void {
        std.mem.swap(Hit, &h.items[a], &h.items[b]);
        std.mem.swap(u64, &h.tie[a], &h.tie[b]);
    }

    fn siftUp(h: *TopK, start: usize) void {
        var i = start;
        while (i > 0) {
            const p = @divFloor(i - 1, 2);
            if (!h.worse(i, p)) break;
            h.swap(i, p);
            i = p;
        }
    }

    fn siftDown(h: *TopK, start: usize) void {
        var i = start;
        for (0..max_k) |_| {
            const l = 2 * i + 1;
            if (l >= h.len) break;
            var m = l;
            if (l + 1 < h.len and h.worse(l + 1, l)) m = l + 1;
            if (!h.worse(m, i)) break;
            h.swap(i, m);
            i = m;
        }
    }

    /// Best first.
    pub fn sorted(h: *const TopK, out: []Hit) usize {
        const n = @min(h.len, out.len);
        var pairs: [max_k]struct { hit: Hit, tie: u64 } = undefined;
        for (0..h.len) |i| pairs[i] = .{ .hit = h.items[i], .tie = h.tie[i] };
        const Pair = @TypeOf(pairs[0]);
        std.sort.pdq(Pair, pairs[0..h.len], {}, struct {
            fn better(_: void, a: Pair, b: Pair) bool {
                if (a.hit.score != b.hit.score) return a.hit.score > b.hit.score;
                return a.tie < b.tie;
            }
        }.better);
        for (0..n) |i| out[i] = pairs[i].hit;
        return n;
    }
};

const lanes = 8;
const Vec = @Vector(lanes, u32);
const no_floor: i32 = std.math.minInt(i32);
const chunk_size: u32 = 8192;

const SharedFloor = struct {
    raw: std.atomic.Value(i32) = .init(no_floor),

    fn load(sf: *const SharedFloor) ?i32 {
        const v = sf.raw.load(.monotonic);
        return if (v == no_floor) null else v;
    }

    fn raise(sf: *SharedFloor, v: i32) i32 {
        const prev = sf.raw.fetchMax(v, .monotonic);
        return @max(prev, v);
    }
};

fn higherFloor(a: ?i32, b: ?i32) ?i32 {
    if (a) |av| {
        if (b) |bv| return @max(av, bv);
        return av;
    }
    return b;
}

const FloorState = struct {
    shared: ?*SharedFloor = null,
    local: ?i32 = null,

    fn sync(fs: *FloorState) void {
        if (fs.shared) |sf| fs.local = higherFloor(fs.local, sf.load());
    }

    fn raise(fs: *FloorState, f: i32) void {
        if (fs.local == null or f > fs.local.?) {
            fs.local = if (fs.shared) |sf| sf.raise(f) else f;
        }
    }
};

/// The entries a table leaves out of results, and the tag its hit ids carry.
/// Each list is sorted ascending.
pub const Scope = struct {
    /// Hides each entry and everything under it.
    dead: []const u32 = &.{},
    /// Hides only the entry itself: a folder that exists to carry a path.
    ghost: []const u32 = &.{},
    /// OR-ed into every hit id, so a caller can tell tables apart.
    tag: u32 = 0,

    fn empty(s: *const Scope) bool {
        return s.dead.len == 0 and s.ghost.len == 0;
    }

    pub fn hides(s: *const Scope, v: *const index.View, id: u32) bool {
        assert(id < v.parent.len);
        if (sortedContains(s.ghost, id)) return true;
        if (s.dead.len == 0) return false;
        var cur = id;
        for (0..index.max_path_depth) |_| {
            if (cur == index.no_parent) return false;
            if (sortedContains(s.dead, cur)) return true;
            const p = v.parent[cur];
            if (p != index.no_parent and p >= cur) return true;
            cur = p;
        }
        return true;
    }
};

pub fn sortedContains(ids: []const u32, id: u32) bool {
    var lo: usize = 0;
    var hi: usize = ids.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (ids[mid] == id) return true;
        if (ids[mid] < id) lo = mid + 1 else hi = mid;
    }
    assert(lo == hi);
    return false;
}

/// One table of a search, with what to leave out of it.
pub const Layer = struct {
    view: *const index.View,
    scope: Scope = .{},
};

/// Requires `lo <= hi <= v.count()`.
pub fn searchRange(v: *const index.View, q: *const Query, lo: u32, hi: u32, heap: *TopK) void {
    searchRangeScoped(v, &.{}, q, lo, hi, heap);
}

fn searchRangeScoped(v: *const index.View, scope: *const Scope, q: *const Query, lo: u32, hi: u32, heap: *TopK) void {
    assert(lo <= hi);
    assert(hi <= v.count());
    var paths: PathCache = undefined;
    paths.initInPlace(q.any_slash);
    var floor_state: FloorState = .{ .local = heap.floor() };
    searchRangeWithFloor(v, scope, q, lo, hi, heap, &paths, &floor_state);
}

fn searchRangeWithFloor(
    v: *const index.View,
    scope: *const Scope,
    q: *const Query,
    lo: u32,
    hi: u32,
    heap: *TopK,
    paths: *PathCache,
    floor_state: *FloorState,
) void {
    assert(lo <= hi);
    assert(hi <= v.count());
    const need: Vec = @splat(q.path_mask);
    var use_name_mask = false;
    var masks = v.path_mask;
    var i = lo;
    var steps: u32 = 0;
    // Eight path masks per compare; most queries reject most lanes here.
    while (i + lanes <= hi) : (i += lanes) {
        if ((steps & 7) == 0) floor_state.sync();
        steps +%= 1;
        if (!q.any_slash and !use_name_mask) {
            if (floor_state.local) |f| if (f > q.one_miss_ceiling) {
                use_name_mask = true;
                masks = v.name_mask;
            };
        }
        const chunk: Vec = masks[i..][0..lanes].*;
        const pass = (chunk & need) == need;
        if (!@reduce(.Or, pass)) continue;
        const bits: u8 = @bitCast(pass);
        var m = bits;
        while (m != 0) : (m &= m - 1) {
            const lane: u32 = @ctz(m);
            scoreOne(v, scope, q, i + lane, heap, paths, floor_state);
        }
    }
    if (i < hi) {
        floor_state.sync();
        if (!q.any_slash and !use_name_mask) {
            if (floor_state.local) |f| if (f > q.one_miss_ceiling) {
                masks = v.name_mask;
            };
        }
        while (i < hi) : (i += 1) {
            if (masks[i] & q.path_mask == q.path_mask) scoreOne(v, scope, q, i, heap, paths, floor_state);
        }
    }
}

/// Fixed-size stack-allocated parent path and slash-verdict cache so
/// interleaved directories reuse reconstructed paths and slash-prefix verdicts
/// without repeated `v.relativePath` walks.
const PathCache = struct {
    const path_slots = 16;
    const verdict_slots = 16384;
    const slot_buf_len = 512;
    const slot_dir_cap = 384;
    const empty_parent: u32 = index.no_parent - 1;
    const verdict_reject: i16 = std.math.minInt(i16);
    const verdict_needs_name: i16 = std.math.minInt(i16) + 1;
    const verdict_pass: i16 = std.math.minInt(i16) + 2;

    const Slot = struct {
        parent: u32,
        start: u16,
        buf: [slot_buf_len]u8,
    };

    slots: [path_slots]Slot,
    verdict_parent: [verdict_slots]u32,
    verdict_code: [verdict_slots]i16,
    fallback_buf: [4096]u8,

    comptime {
        assert(@sizeOf(PathCache) <= 128 * 1024);
        assert(slot_dir_cap + 1 < slot_buf_len);
    }

    fn initInPlace(c: *PathCache, init_verdicts: bool) void {
        for (&c.slots) |*s| s.parent = empty_parent;
        if (init_verdicts) {
            @memset(&c.verdict_parent, empty_parent);
        }
    }

    inline fn slotIndex(parent: u32) usize {
        return @intCast((parent *% 2654435761) >> 28);
    }

    inline fn verdictIndex(parent: u32) usize {
        return @intCast((parent *% 2654435761) >> 18);
    }

    const SlashVerdict = union(enum) {
        reject,
        fixed_score: i32,
        needs_name,
        unknown,
    };

    inline fn lookupSlash(c: *const PathCache, parent: u32) SlashVerdict {
        const vi = verdictIndex(parent);
        if (c.verdict_parent[vi] != parent) return .unknown;
        const code = c.verdict_code[vi];
        if (code == verdict_reject) return .reject;
        if (code == verdict_needs_name) return .needs_name;
        if (code == verdict_pass) return .unknown;
        return .{ .fixed_score = code };
    }

    inline fn storeVerdict(c: *PathCache, parent: u32, code: i16) void {
        const vi = verdictIndex(parent);
        c.verdict_parent[vi] = parent;
        c.verdict_code[vi] = code;
    }

    /// Loads `parent`'s relative path into a slot (zero-copy when `dir.len <= slot_dir_cap`)
    /// or into `fallback_buf`. Returns the directory slice without trailing `/`.
    fn dirOf(c: *PathCache, v: *const index.View, parent: u32) ?[]const u8 {
        assert(parent < v.parent.len);
        const slot = &c.slots[slotIndex(parent)];
        if (slot.parent == parent) {
            assert(slot.start <= slot_dir_cap);
            return slot.buf[slot.start..slot_dir_cap];
        }
        if (v.relativePath(parent, slot.buf[0..slot_dir_cap])) |dir| {
            const start = slot_dir_cap - dir.len;
            slot.start = @intCast(start);
            slot.buf[slot_dir_cap] = '/';
            slot.parent = parent;
            return dir;
        }
        return v.relativePath(parent, &c.fallback_buf);
    }

    fn of(c: *PathCache, v: *const index.View, id: u32, name: []const u8) ?[]const u8 {
        assert(id < v.parent.len);
        const parent = v.parent[id];
        if (parent == index.no_parent) return name;
        const slot = &c.slots[slotIndex(parent)];
        if (slot.parent == parent) {
            const start: usize = slot.start;
            assert(start <= slot_dir_cap);
            const name_pos = slot_dir_cap + 1;
            if (name_pos + name.len <= slot_buf_len) {
                @memcpy(slot.buf[name_pos..][0..name.len], name);
                return slot.buf[start .. name_pos + name.len];
            }
            const dlen = slot_dir_cap - start;
            if (dlen + 1 + name.len > c.fallback_buf.len) return null;
            @memcpy(c.fallback_buf[0 .. dlen + 1], slot.buf[start..name_pos]);
            @memcpy(c.fallback_buf[dlen + 1 ..][0..name.len], name);
            return c.fallback_buf[0 .. dlen + 1 + name.len];
        }

        // Fast zero-copy path: write `dir` directly into the tail of `slot.buf[0..slot_dir_cap]`.
        if (v.relativePath(parent, slot.buf[0..slot_dir_cap])) |dir| {
            const start = slot_dir_cap - dir.len;
            slot.start = @intCast(start);
            slot.buf[slot_dir_cap] = '/';
            slot.parent = parent;
            const name_pos = slot_dir_cap + 1;
            if (name_pos + name.len <= slot_buf_len) {
                @memcpy(slot.buf[name_pos..][0..name.len], name);
                return slot.buf[start .. name_pos + name.len];
            }
            if (dir.len + 1 + name.len > c.fallback_buf.len) return null;
            @memcpy(c.fallback_buf[0 .. dir.len + 1], slot.buf[start..name_pos]);
            @memcpy(c.fallback_buf[dir.len + 1 ..][0..name.len], name);
            return c.fallback_buf[0 .. dir.len + 1 + name.len];
        }

        const dir = v.relativePath(parent, &c.fallback_buf) orelse return null;
        if (dir.len + 1 + name.len > c.fallback_buf.len) return null;
        std.mem.copyForwards(u8, c.fallback_buf[0..dir.len], dir);
        c.fallback_buf[dir.len] = '/';
        @memcpy(c.fallback_buf[dir.len + 1 ..][0..name.len], name);
        return c.fallback_buf[0 .. dir.len + 1 + name.len];
    }
};

/// What a bare term costs when only the folders above a file match it. Large
/// enough that any name match outranks every folder-only match, which is how
/// Spotlight orders them, and which lets the path fallback be pruned once the
/// top k holds name matches.
pub const path_only_penalty: i32 = 1000;

fn offerHit(
    v: *const index.View,
    scope: *const Scope,
    id: u32,
    name_len: usize,
    total: i32,
    heap: *TopK,
    floor_state: *FloorState,
) void {
    // Fewer path components and a shorter name break ties, so `Documents`
    // beats `Documents/old/Documents` for the query "documents". The id comes
    // last so equal hits order the same however the table was split.
    const tagged = id | scope.tag;
    const tie = @as(u64, v.depth[id]) << 48 | @as(u64, @min(name_len, 0xffff)) << 32 | tagged;
    // Checked only for a candidate that would place, so hidden entries cost
    // nothing on the way in and an empty scope costs one branch.
    if (!scope.empty() and heap.admits(total, tie) and scope.hides(v, id)) return;
    heap.offer(.{ .id = tagged, .score = total }, tie);
    if (heap.floor()) |f| floor_state.raise(f);
}

fn scoreOne(
    v: *const index.View,
    scope: *const Scope,
    q: *const Query,
    id: u32,
    heap: *TopK,
    paths: *PathCache,
    floor_state: *FloorState,
) void {
    assert(id < v.name_mask.len);
    assert(q.n <= max_terms);
    const active_floor = floor_state.local;
    const name_mask = v.name_mask[id];

    if (q.any_slash) {
        if (v.depth[id] <= q.max_slash_count) return;
        const parent = v.parent[id];
        if (parent == index.no_parent) return;
        if (v.path_mask[parent] & q.dir_prefix_mask != q.dir_prefix_mask) return;

        if (q.n == 1) {
            const term = q.term(0);
            const has_last = (name_mask & q.last_char_mask) == q.last_char_mask;
            switch (paths.lookupSlash(parent)) {
                .reject => return,
                .fixed_score => |s| {
                    if (active_floor) |f| if (s < f) return;
                    offerHit(v, scope, id, v.name_len[id], s, heap, floor_state);
                    return;
                },
                .needs_name => {
                    if (!has_last) return;
                },
                .unknown => {
                    if (!has_last) {
                        // Last char is not in `name`, so `term` must match inside `parent` alone.
                        const dir = paths.dirOf(v, parent) orelse {
                            paths.storeVerdict(parent, PathCache.verdict_reject);
                            return;
                        };
                        if (match.score(dir, term, dir.len)) |s| {
                            paths.storeVerdict(parent, @intCast(s));
                            if (active_floor) |f| if (s < f) return;
                            offerHit(v, scope, id, v.name_len[id], s, heap, floor_state);
                            return;
                        }
                        const prefix = q.dirPrefix(0);
                        const code: i16 = if (prefix.len > 0 and !match.isSubsequenceFold(dir, prefix))
                            PathCache.verdict_reject
                        else
                            PathCache.verdict_needs_name;
                        paths.storeVerdict(parent, code);
                        return;
                    }
                },
            }
            const name = v.name(id);
            if (active_floor) |floor| {
                if (match.upperBoundSlash(term.len) < floor) return;
            }
            const p = paths.of(v, id, name) orelse return;
            const name_start = p.len - name.len;
            const res = match.scoreWithEnd(p, term, name_start) orelse {
                const dir = p[0 .. name_start - 1];
                const prefix = q.dirPrefix(0);
                const code: i16 = if (prefix.len > 0 and !match.isSubsequenceFold(dir, prefix))
                    PathCache.verdict_reject
                else
                    PathCache.verdict_needs_name;
                paths.storeVerdict(parent, code);
                return;
            };
            const dir_len = name_start - 1;
            if (res.end < dir_len) {
                paths.storeVerdict(parent, @intCast(res.score));
            } else {
                paths.storeVerdict(parent, PathCache.verdict_needs_name);
            }
            if (active_floor) |f| if (res.score < f) return;
            offerHit(v, scope, id, name.len, res.score, heap, floor_state);
            return;
        }

        if (paths.lookupSlash(parent) == .reject) return;
    }

    if (q.n == 1 and !q.has_slash[0] and name_mask & q.path_mask != q.path_mask) {
        if (active_floor) |f| if (q.one_miss_ceiling < f) return;
    }

    const name = v.name(id);
    var term_ub: [max_terms]i32 = undefined;
    var ceiling: i32 = 0;
    if (active_floor) |floor| {
        for (0..q.n) |ti| {
            const term = q.term(ti);
            const ub = if (q.has_slash[ti])
                match.upperBoundSlash(term.len)
            else if (name_mask & q.term_mask[ti] == q.term_mask[ti])
                match.upperBound(name, term)
            else
                match.upperBoundPathOnly(term.len) - path_only_penalty;
            term_ub[ti] = ub;
            ceiling += ub;
        }
        if (ceiling < floor) return;
    }

    var path: ?[]const u8 = null;
    var total: i32 = 0;
    for (0..q.n) |ti| {
        const term = q.term(ti);
        if (!q.has_slash[ti] and name_mask & q.term_mask[ti] == q.term_mask[ti]) {
            if (match.score(name, term, 0)) |s| {
                total += s;
                if (active_floor) |floor| {
                    ceiling = ceiling - term_ub[ti] + s;
                    if (ceiling < floor) return;
                }
                continue;
            }
            if (active_floor) |floor| {
                const fallback_ub = match.upperBoundPathOnly(term.len) - path_only_penalty;
                ceiling = ceiling - term_ub[ti] + fallback_ub;
                if (ceiling < floor) return;
                term_ub[ti] = fallback_ub;
            }
        }
        if (path == null) {
            if (v.parent[id] == index.no_parent) return;
            path = paths.of(v, id, name) orelse return;
        }
        const p = path.?;
        const raw = match.score(p, term, p.len - name.len) orelse {
            if (q.has_slash[ti]) {
                const dir = p[0 .. p.len - name.len - 1];
                const prefix = q.dirPrefix(ti);
                if (prefix.len > 0 and !match.isSubsequenceFold(dir, prefix)) {
                    paths.storeVerdict(v.parent[id], PathCache.verdict_reject);
                }
            }
            return;
        };
        const s = if (q.has_slash[ti]) raw else raw - path_only_penalty;
        total += s;
        if (active_floor) |floor| {
            ceiling = ceiling - term_ub[ti] + s;
            if (ceiling < floor) return;
        }
    }
    offerHit(v, scope, id, name.len, total, heap, floor_state);
}

const WorkerCtx = struct {
    v: *const index.View,
    scope: *const Scope,
    q: *const Query,
    n: u32,
    next: *std.atomic.Value(u32),
    shared_floor: *SharedFloor,
    heap: *TopK,
    qos: ?Qos = null,
};

fn searchWorker(ctx: WorkerCtx) void {
    assert(ctx.n <= ctx.v.count());
    if (ctx.qos != null) Qos.apply(ctx.qos);
    var paths: PathCache = undefined;
    paths.initInPlace(ctx.q.any_slash);
    var floor_state: FloorState = .{ .shared = ctx.shared_floor };
    const max_chunks: u32 = @divFloor(ctx.n, chunk_size) + 2;
    for (0..max_chunks) |_| {
        const lo = ctx.next.fetchAdd(chunk_size, .monotonic);
        if (lo >= ctx.n) break;
        const hi = @min(ctx.n, lo + chunk_size);
        searchRangeWithFloor(ctx.v, ctx.scope, ctx.q, lo, hi, ctx.heap, &paths, &floor_state);
    }
}

/// Splits the table across threads when it is large enough to pay for them.
pub fn search(v: *const index.View, text: []const u8, out: []Hit) usize {
    return searchLayers(&.{.{ .view = v }}, text, out);
}

/// One top-k across several tables, each read through its own scope.
pub fn searchLayers(layers: []const Layer, text: []const u8, out: []Hit) usize {
    const q = Query.parse(text);
    if (q.n == 0) return 0;
    var merged: TopK = undefined;
    merged.initInPlace(out.len);
    for (layers) |*layer| searchInto(layer, &q, &merged);
    const count = merged.sorted(out);
    assert(count <= out.len);
    return count;
}

fn searchInto(layer: *const Layer, q: *const Query, merged: *TopK) void {
    const v = layer.view;
    const n = v.count();
    const threads = threadCount(n);
    if (threads <= 1) return searchRangeScoped(v, &layer.scope, q, 0, n, merged);

    var heaps: [max_threads]TopK = undefined;
    var handles: [max_threads]?std.Thread = @splat(null);
    var next: std.atomic.Value(u32) = .init(0);
    var shared_floor: SharedFloor = .{};
    const qos = Qos.current();
    for (0..threads) |ti| {
        heaps[ti].initInPlace(merged.k);
        const ctx: WorkerCtx = .{
            .v = v,
            .scope = &layer.scope,
            .q = q,
            .n = n,
            .next = &next,
            .shared_floor = &shared_floor,
            .heap = &heaps[ti],
            .qos = qos,
        };
        if (ti == 0) continue;
        handles[ti] = std.Thread.spawn(
            .{ .stack_size = 256 * 1024 },
            searchWorker,
            .{ctx},
        ) catch null;
    }
    searchWorker(.{
        .v = v,
        .scope = &layer.scope,
        .q = q,
        .n = n,
        .next = &next,
        .shared_floor = &shared_floor,
        .heap = &heaps[0],
    });

    for (0..threads) |ti| {
        if (handles[ti]) |h| h.join();
        for (heaps[ti].items[0..heaps[ti].len], heaps[ti].tie[0..heaps[ti].len]) |hit, tie| {
            merged.offer(hit, tie);
        }
    }
    assert(merged.len <= merged.k);
}

pub fn searchSingleThread(v: *const index.View, text: []const u8, out: []Hit) usize {
    const q = Query.parse(text);
    if (q.n == 0) return 0;
    return runSingleThread(v, &q, v.count(), out);
}

fn runSingleThread(v: *const index.View, q: *const Query, n: u32, out: []Hit) usize {
    assert(n <= v.count());
    var heap: TopK = undefined;
    heap.initInPlace(out.len);
    searchRangeScoped(v, &.{}, q, 0, n, &heap);
    const count = heap.sorted(out);
    assert(count <= out.len);
    return count;
}

const max_threads = 8;
/// Below this a spawn costs more than the scan it would split.
const parallel_threshold = 200_000;

fn threadCount(n: u32) usize {
    if (n < parallel_threshold) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    return @max(1, @min(cpus, max_threads, @divFloor(n, @divExact(parallel_threshold, 2))));
}

const t = std.testing;

fn fixture(b: *index.Builder) !void {
    const docs = try b.add(index.no_parent, "Documents", .{ .dir = true });
    const tax = try b.add(docs, "tax", .{ .dir = true });
    _ = try b.add(tax, "2025-return.pdf", .{});
    _ = try b.add(docs, "budget.xlsx", .{});
    const proj = try b.add(index.no_parent, "projects", .{ .dir = true });
    const ns = try b.add(proj, "nanospot", .{ .dir = true });
    _ = try b.add(ns, "README.md", .{});
    _ = try b.add(ns, "Package.swift", .{});
}

fn top(v: index.View, q: []const u8, buf: []u8) ?[]const u8 {
    var hits: [8]Hit = undefined;
    const n = search(&v, q, &hits);
    if (n == 0) return null;
    return v.relativePath(hits[0].id, buf);
}

test "finds by name, by path, and by terms" {
    var b = index.Builder.init(t.allocator);
    defer b.deinit();
    try fixture(&b);
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("Documents/budget.xlsx", top(b.view(), "budget", &buf).?);
    try t.expectEqualStrings("projects/nanospot/Package.swift", top(b.view(), "pkgswift", &buf).?);
    try t.expectEqualStrings("Documents/tax/2025-return.pdf", top(b.view(), "tax/2025", &buf).?);
    try t.expectEqualStrings("projects/nanospot/README.md", top(b.view(), "nano readme", &buf).?);
    try t.expect(top(b.view(), "zzz", &buf) == null);
}

test "top-k keeps the best and orders them" {
    var h = TopK.init(3);
    for ([_]i32{ 5, 1, 9, 7, 3 }, 0..) |s, i| h.offer(.{ .id = @intCast(i), .score = s }, 0);
    var out: [3]Hit = undefined;
    try t.expectEqual(@as(usize, 3), h.sorted(&out));
    try t.expectEqual(@as(i32, 9), out[0].score);
    try t.expectEqual(@as(i32, 7), out[1].score);
    try t.expectEqual(@as(i32, 5), out[2].score);
}

test "parallel path agrees with serial" {
    var b = index.Builder.init(t.allocator);
    defer b.deinit();
    var name_buf: [32]u8 = undefined;
    const root = try b.add(index.no_parent, "r", .{ .dir = true });
    for (0..parallel_threshold + 1000) |i| {
        const nm = try std.fmt.bufPrint(&name_buf, "file{d}.txt", .{i});
        _ = try b.add(root, nm, .{});
    }
    var par: [16]Hit = undefined;
    const view = b.view();
    const np = search(&view, "file12345", &par);
    var heap = TopK.init(16);
    const q = Query.parse("file12345");
    searchRange(&view, &q, 0, b.count(), &heap);
    var ser: [16]Hit = undefined;
    const ns = heap.sorted(&ser);
    try t.expectEqual(ns, np);
    for (par[0..np], ser[0..ns]) |a, c| try t.expectEqual(a, c);
}

test "parallel search matches single-thread output identically across skewed directories and queries" {
    var b = index.Builder.init(t.allocator);
    defer b.deinit();
    const early = try b.add(index.no_parent, "work", .{ .dir = true });
    _ = try b.add(early, "doc", .{});
    _ = try b.add(early, "doc.txt", .{});
    _ = try b.add(early, "report-2026.pdf", .{});

    var name_buf: [48]u8 = undefined;
    const docs_dir = try b.add(index.no_parent, "doc", .{ .dir = true });
    const tax_dir = try b.add(docs_dir, "tax", .{ .dir = true });
    for (0..parallel_threshold + 20_000) |i| {
        const parent = if (i < 120_000) docs_dir else if (i % 7 == 0) tax_dir else early;
        const nm = switch (i % 5) {
            0 => try std.fmt.bufPrint(&name_buf, "item-{d}-2026.txt", .{i}),
            1 => try std.fmt.bufPrint(&name_buf, "alpha-{d}.md", .{i}),
            2 => try std.fmt.bufPrint(&name_buf, "report_{d}.pdf", .{i}),
            3 => try std.fmt.bufPrint(&name_buf, "doc_note_{d}.txt", .{i}),
            else => try std.fmt.bufPrint(&name_buf, "misc-{d}.bin", .{i}),
        };
        _ = try b.add(parent, nm, .{});
    }

    const v = b.view();
    const queries = [_][]const u8{
        "doc", "2026", "report", "doc tax", "doc/item", "alpha", "a", "zzzq",
    };
    for (queries) |qtext| {
        var par: [60]Hit = undefined;
        var ser: [60]Hit = undefined;
        const np = search(&v, qtext, &par);
        const ns = searchSingleThread(&v, qtext, &ser);
        try t.expectEqual(ns, np);
        for (par[0..np], ser[0..ns]) |a, c| try t.expectEqual(c, a);
    }
}

fn bruteScore(v: index.View, q: *const Query, id: u32) ?i32 {
    const name = v.name(id);
    var buf: [4096]u8 = undefined;
    const p = v.relativePath(id, &buf) orelse return null;
    const name_start = p.len - name.len;
    var total: i32 = 0;
    for (0..q.n) |ti| {
        const term = q.term(ti);
        if (!q.has_slash[ti]) {
            if (match.score(name, term, 0)) |s| {
                total += s;
                continue;
            }
            total += (match.score(p, term, name_start) orelse return null) - path_only_penalty;
        } else {
            total += match.score(p, term, name_start) orelse return null;
        }
    }
    return total;
}

test "SIMD tightening and PathCache pruning match brute-force results identically" {
    var b = index.Builder.init(t.allocator);
    defer b.deinit();
    const lib = try b.add(index.no_parent, "lib", .{ .dir = true });
    const sub = try b.add(lib, "alpha", .{ .dir = true });
    const docs = try b.add(index.no_parent, "doc", .{ .dir = true });
    const tax = try b.add(docs, "tax", .{ .dir = true });
    var nbuf: [32]u8 = undefined;
    for (0..300) |i| {
        const nm = try std.fmt.bufPrint(&nbuf, "item_{d}.zig", .{i});
        _ = try b.add(sub, nm, .{});
    }
    _ = try b.add(sub, "x_match.zig", .{});
    _ = try b.add(lib, "beta_x.txt", .{});
    _ = try b.add(tax, "return_a.pdf", .{});
    _ = try b.add(docs, "tax_note.md", .{});
    _ = try b.add(index.no_parent, "a", .{ .dir = true });
    _ = try b.add(index.no_parent, "tax", .{ .dir = true });

    const v = b.view();
    const queries = [_][]const u8{ "item", "lib/x", "a//b", "doc tax", "lib/beta", "x" };
    for (queries) |qtext| {
        const q = Query.parse(qtext);
        var got_heap = TopK.init(16);
        searchRange(&v, &q, 0, v.count(), &got_heap);
        var got: [16]Hit = undefined;
        const ng = got_heap.sorted(&got);

        var want_heap = TopK.init(16);
        var id: u32 = 0;
        while (id < v.count()) : (id += 1) {
            if (bruteScore(v, &q, id)) |s| {
                const nm = v.name(id);
                const tie = @as(u64, v.depth[id]) << 48 | @as(u64, @min(nm.len, 0xffff)) << 32 | id;
                want_heap.offer(.{ .id = id, .score = s }, tie);
            }
        }
        var want: [16]Hit = undefined;
        const nw = want_heap.sorted(&want);
        try t.expectEqual(nw, ng);
        for (got[0..ng], want[0..nw]) |a, c| try t.expectEqual(c, a);
    }
}

test "interleaved directories, multi-slash queries, and mid-loop pruning match brute-force" {
    var b = index.Builder.init(t.allocator);
    defer b.deinit();

    // Build > 20 directories so PathCache slots and slash verdict cache are both exercised.
    var dirs: [24]u32 = undefined;
    const lib = try b.add(index.no_parent, "lib", .{ .dir = true });
    const src = try b.add(index.no_parent, "src", .{ .dir = true });
    const build_dir = try b.add(src, "build", .{ .dir = true });
    const internal = try b.add(build_dir, "internal", .{ .dir = true });
    const docs = try b.add(index.no_parent, "doc", .{ .dir = true });
    const tax = try b.add(docs, "tax", .{ .dir = true });
    const deep = try b.add(tax, "2025", .{ .dir = true });
    dirs[0] = lib;
    dirs[1] = src;
    dirs[2] = build_dir;
    dirs[3] = internal;
    dirs[4] = docs;
    dirs[5] = tax;
    dirs[6] = deep;
    var dbuf: [32]u8 = undefined;
    for (7..dirs.len) |i| {
        const parent = if (i % 3 == 0) lib else if (i % 3 == 1) internal else deep;
        const nm = try std.fmt.bufPrint(&dbuf, "sub_{d}", .{i});
        dirs[i] = try b.add(parent, nm, .{ .dir = true });
    }

    // Seed strong name matches first so the TopK floor rises early and exercises mid-loop pruning.
    var nbuf: [48]u8 = undefined;
    for (0..32) |i| {
        const nm = try std.fmt.bufPrint(&nbuf, "png_{d}.png", .{i});
        _ = try b.add(docs, nm, .{});
    }
    // Interleave children across all 24 directories, including names that pass name_mask
    // (e.g. "gnp_..." for "png", "xat_cod_..." for "doc tax") but miss subsequence order.
    for (0..480) |i| {
        const parent = dirs[i % dirs.len];
        const nm = switch (i % 6) {
            0 => try std.fmt.bufPrint(&nbuf, "gnp_miss_{d}.txt", .{i}),
            1 => try std.fmt.bufPrint(&nbuf, "xat_cod_{d}.md", .{i}),
            2 => try std.fmt.bufPrint(&nbuf, "x_item_{d}.zig", .{i}),
            3 => try std.fmt.bufPrint(&nbuf, "doc_tax_{d}.pdf", .{i}),
            4 => try std.fmt.bufPrint(&nbuf, "sub_x_{d}.png", .{i}),
            else => try std.fmt.bufPrint(&nbuf, "plain_{d}.bin", .{i}),
        };
        _ = try b.add(parent, nm, .{});
    }

    const v = b.view();
    const queries = [_][]const u8{
        "lib/x",
        "lib/sub/x",
        "doc/tax/2025",
        "doc//2025",
        "/x",
        "lib/",
        "doc lib/x",
        "doc tax",
        "png",
        "src/build/internal/x",
    };
    for (queries) |qtext| {
        const q = Query.parse(qtext);
        var got_heap = TopK.init(16);
        searchRange(&v, &q, 0, v.count(), &got_heap);
        var got: [16]Hit = undefined;
        const ng = got_heap.sorted(&got);

        var want_heap = TopK.init(16);
        var id: u32 = 0;
        while (id < v.count()) : (id += 1) {
            if (bruteScore(v, &q, id)) |s| {
                const nm = v.name(id);
                const tie = @as(u64, v.depth[id]) << 48 | @as(u64, @min(nm.len, 0xffff)) << 32 | id;
                want_heap.offer(.{ .id = id, .score = s }, tie);
            }
        }
        var want: [16]Hit = undefined;
        const nw = want_heap.sorted(&want);
        try t.expectEqual(nw, ng);
        for (got[0..ng], want[0..nw]) |a, c| try t.expectEqual(c, a);
    }
}
