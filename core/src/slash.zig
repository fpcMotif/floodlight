const std = @import("std");
const index = @import("index.zig");
const match = @import("match.zig");
const assert = std.debug.assert;

pub const max_len = 16;
pub const max_name = 1024;

const Piece = struct {
    text: []const u8,
    low: []const u8,
    has: [4]u64,
    is_name: bool,

    fn init(buf: *[max_name + 1]u8, text: []const u8, is_name: bool) Piece {
        assert(text.len <= buf.len);
        var has: [4]u64 = @splat(0);
        for (text, buf[0..text.len]) |c, *l| {
            l.* = std.ascii.toLower(c);
            has[l.* >> 6] |= @as(u64, 1) << @intCast(l.* & 63);
        }
        return .{ .text = text, .low = buf[0..text.len], .has = has, .is_name = is_name };
    }

    inline fn holds(p: *const Piece, c: u8) bool {
        return p.has[c >> 6] & (@as(u64, 1) << @intCast(c & 63)) != 0;
    }
};

const Run = struct {
    j: usize,
    score: i32,
    last: ?isize,

    fn gapAfter(r: Run, p: Piece) u8 {
        const gap = @as(isize, @intCast(p.low.len)) - 1 - r.last.?;
        assert(gap >= 0);
        return @intCast(@min(gap, 33));
    }
};

fn scoreRun(term: []const u8, run: *Run, p: Piece, from: usize) void {
    assert(run.j <= term.len);
    var k = from;
    while (run.j < term.len and p.holds(term[run.j])) : (k += 1) {
        k = std.mem.indexOfScalarPos(u8, p.low, k, term[run.j]) orelse break;
        const c = p.text[k];
        var bonus: i32 = 0;
        if (p.is_name and k == 0) {
            bonus = match.bonus_name_start;
        } else if (k == 0 or isSeparator(p.text[k - 1])) {
            bonus = match.bonus_boundary;
        } else if (std.ascii.isUpper(c) and std.ascii.isLower(p.text[k - 1])) {
            bonus = match.bonus_camel;
        }
        if (run.j == 0) bonus *= 2;
        var sc = match.score_match + bonus;
        if (p.is_name) sc += match.bonus_in_name;
        if (run.last) |last| {
            const gap = @as(isize, @intCast(k)) - last - 1;
            assert(gap >= 0);
            sc += if (gap == 0) match.bonus_consecutive else -gapPenalty(@intCast(gap));
        }
        run.score += sc;
        run.last = @intCast(k);
        run.j += 1;
    }
    assert(run.j <= term.len);
}

inline fn isSeparator(c: u8) bool {
    return switch (c) {
        '/', '-', '_', '.', ' ' => true,
        else => false,
    };
}

const Backward = struct { left: usize, start: usize };

fn backward(term: []const u8, unmatched: usize, p: Piece, end: usize) Backward {
    assert(unmatched <= term.len);
    assert(end <= p.low.len);
    var j = unmatched;
    var i = end;
    while (i > 0 and j > 0) {
        if (!p.holds(term[j - 1])) return .{ .left = j, .start = 0 };
        i -= 1;
        if (p.low[i] == term[j - 1]) j -= 1;
    }
    return .{ .left = j, .start = i };
}

fn forward(term: []const u8, from: usize, p: Piece) struct { j: usize, end: ?usize } {
    assert(from < term.len);
    var j = from;
    var i: usize = 0;
    while (p.holds(term[j])) : (i += 1) {
        i = std.mem.indexOfScalarPos(u8, p.low, i, term[j]) orelse break;
        j += 1;
        if (j == term.len) return .{ .j = j, .end = i };
    }
    assert(j < term.len);
    return .{ .j = j, .end = null };
}

const Tail = extern struct {
    y: u8,
    gap: u8,
    score: i16,

    const none: Tail = .{ .y = 0xff, .gap = 0, .score = 0 };

    fn run(tail: Tail) ?Run {
        if (tail.y == 0xff) return null;
        return .{ .j = tail.y, .score = tail.score, .last = -1 - @as(isize, tail.gap) };
    }
};

pub const State = extern struct {
    id: u32,
    reach: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    whole: i32,
    best: i32,
    tails: [max_len]Tail,

    const root: State = .{
        .id = index.no_parent,
        .reach = 0,
        .whole = 0,
        .best = 0,
        .tails = @splat(Tail.none),
    };

    fn child(parent: *const State, term: []const u8, id: u32, name: []const u8) ?State {
        assert(term.len <= max_len);
        assert(parent.reach <= term.len);
        var out: State = .{
            .id = id,
            .reach = parent.reach,
            .whole = parent.whole,
            .best = parent.whole,
            .tails = @splat(Tail.none),
        };
        if (parent.reach == term.len) return out;

        if (name.len + 1 > max_name) return null;
        var text: [max_name + 1]u8 = undefined;
        @memcpy(text[0..name.len], name);
        text[name.len] = '/';
        var low: [max_name + 1]u8 = undefined;
        const p = Piece.init(&low, text[0 .. name.len + 1], false);

        const fwd = forward(term, parent.reach, p);
        out.reach = @intCast(fwd.j);
        if (fwd.end) |end| {
            out.whole = finish(term, parent, p, end) orelse return null;
            out.best = out.whole;
            return out;
        }
        out.best = std.math.minInt(i32);
        const after_slash = if (std.mem.lastIndexOfScalar(u8, term, '/')) |i| i + 1 else 0;
        for (1..@as(usize, out.reach) + 1) |x| {
            const back = backward(term, x, p, p.low.len);
            var r: Run = undefined;
            if (back.left == 0) {
                r = .{ .j = 0, .score = 0, .last = null };
                scoreRun(term, &r, p, back.start);
            } else {
                r = parent.tails[back.left].run() orelse continue;
                scoreRun(term, &r, p, 0);
            }
            const gap = r.gapAfter(p);
            out.tails[x] = .{ .y = @intCast(r.j), .gap = gap, .score = @intCast(r.score) };
            if (x >= after_slash) {
                out.best = @max(out.best, r.score + nameMost(term.len - r.j, gap));
            }
        }
        assert(out.reach < term.len);
        return out;
    }
};

fn nameMost(left: usize, gap: u8) i32 {
    assert(left > 0);
    const in_name = match.score_match + match.bonus_in_name;
    const at_start = in_name + match.bonus_name_start +
        if (gap == 0) match.bonus_consecutive else -gapPenalty(gap);
    const later = in_name + match.bonus_boundary - gapPenalty(gap + 1);
    const per_char = in_name + match.bonus_boundary + match.bonus_consecutive;
    const rest: i32 = @intCast((left - 1) * per_char);
    return @max(at_start, later) + rest;
}

fn gapPenalty(gap: usize) i32 {
    assert(gap > 0);
    const g: i32 = @intCast(@min(gap, 32));
    return match.penalty_gap_start + (g - 1) * match.penalty_gap_extend;
}

fn finish(term: []const u8, parent: *const State, p: Piece, end: usize) ?i32 {
    assert(end < p.low.len);
    const back = backward(term, term.len, p, end + 1);
    var r: Run = undefined;
    if (back.left == 0) {
        r = .{ .j = 0, .score = 0, .last = null };
        scoreRun(term, &r, p, back.start);
    } else {
        r = parent.tails[back.left].run() orelse return null;
        scoreRun(term, &r, p, 0);
    }
    assert(r.j == term.len);
    return r.score;
}

pub noinline fn scoreFile(term: []const u8, parent: *const State, name: []const u8) ?i32 {
    assert(name.len <= max_name);
    assert(term.len <= max_len);
    const bonus = match.nameBonus(name, term);
    if (parent.reach == term.len) return parent.whole + bonus;
    var low: [max_name + 1]u8 = undefined;
    const p = Piece.init(&low, name, true);
    const end = forward(term, parent.reach, p).end orelse return null;
    return (finish(term, parent, p, end) orelse return null) + bonus;
}

pub const Memo = struct {
    const slot_bits = 8;
    const slots = 1 << slot_bits;
    const max_chain = 256;
    const warmup = 4096;

    states: [slots]State,
    lookups: u32,
    built: u32,

    pub fn reset(m: *Memo) void {
        for (&m.states) |*s| s.id = index.no_parent;
        m.lookups = 0;
        m.built = 0;
    }

    fn slot(id: u32) usize {
        const s = (id *% 0x9e3779b1) >> (32 - slot_bits);
        assert(s < slots);
        return s;
    }

    pub inline fn get(m: *Memo, v: *const index.View, term: []const u8, dir: u32) ?*const State {
        if (dir >= v.parent.len) return null;
        assert(term.len <= max_len);
        if (m.lookups >= warmup and m.built > m.lookups) return null;
        m.lookups +|= 1;
        const hit = &m.states[slot(dir)];
        if (hit.id == dir) return hit;
        return m.build(v, term, dir);
    }

    noinline fn build(m: *Memo, v: *const index.View, term: []const u8, dir: u32) ?*const State {
        assert(dir != index.no_parent);
        var chain: [max_chain]u32 = undefined;
        var n: usize = 0;
        var above: State = State.root;
        var up = dir;
        while (up != index.no_parent) {
            if (up >= v.parent.len) return null;
            const s = &m.states[slot(up)];
            if (s.id == up) {
                above = s.*;
                break;
            }
            if (n == chain.len) return null;
            chain[n] = up;
            n += 1;
            const p = v.parent[up];
            if (p != index.no_parent and p >= up) return null;
            up = p;
        }
        m.built +|= @intCast(n);
        while (n > 0) {
            n -= 1;
            const d = chain[n];
            above = State.child(&above, term, d, v.name(d)) orelse return null;
            m.states[slot(d)] = above;
        }
        const hit = &m.states[slot(dir)];
        assert(hit.id == dir);
        return hit;
    }
};

const t = std.testing;

fn expectSame(b: *index.Builder, term: []const u8) !void {
    const v = b.view();
    var memo: Memo = undefined;
    memo.reset();
    var buf: [512]u8 = undefined;
    for (0..v.count()) |i| {
        const id: u32 = @intCast(i);
        const parent = v.parent[id];
        if (parent == index.no_parent) continue;
        const path = v.relativePath(id, &buf).?;
        const want = match.score(path, term, path.len - v.name(id).len);
        const dir = memo.get(&v, term, parent) orelse retry: {
            memo.reset();
            break :retry memo.get(&v, term, parent).?;
        };
        const got = scoreFile(term, dir, v.name(id));
        if (got) |s| if (std.mem.indexOfScalar(u8, term, '/') != null) {
            try t.expect(s <= dir.best);
        };
        try t.expectEqual(want, got);
    }
}

test "directory summaries score a file exactly as its full path scores" {
    var b = index.Builder.init(t.allocator);
    defer b.deinit();
    var prng = std.Random.DefaultPrng.init(42);
    const r = prng.random();
    const alphabet = "abcli-_.xB";
    var dirs: std.ArrayList(u32) = .empty;
    defer dirs.deinit(t.allocator);
    var name: [12]u8 = undefined;
    for (0..4000) |_| {
        const len = 1 + r.uintLessThan(usize, name.len);
        for (name[0..len]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const parent = if (dirs.items.len == 0 or r.uintLessThan(u32, 8) == 0)
            index.no_parent
        else
            dirs.items[r.uintLessThan(usize, dirs.items.len)];
        const is_dir = r.uintLessThan(u32, 3) == 0;
        const id = try b.add(parent, name[0..len], .{ .dir = is_dir });
        if (is_dir) try dirs.append(t.allocator, id);
    }
    const terms = [_][]const u8{
        "a/b", "lib/x", "b/i", "a/", "/a", "/", "c/l/a", "ab/c.x", "b-/a", "x", "abc", "a//b",
    };
    for (terms) |term| try expectSame(&b, term);
}

test "Memo.get returns null for out-of-range parent ids" {
    const path_masks = [_]u32{0xffffffff};
    const name_masks = [_]u32{0xffffffff};
    const parents = [_]u32{1};
    const offs = [_]u32{0};
    const lens = [_]u16{1};
    const fl = [_]index.Flags{.{}};
    const depths = [_]u8{1};
    const v: index.View = .{
        .path_mask = &path_masks,
        .name_mask = &name_masks,
        .parent = &parents,
        .name_off = &offs,
        .name_len = &lens,
        .flags = &fl,
        .depth = &depths,
        .names = "b",
        .root = "",
    };
    var memo: Memo = undefined;
    memo.reset();
    try t.expect(memo.get(&v, "a/b", v.parent[0]) == null);
    try t.expect(memo.get(&v, "a/b", index.no_parent) == null);
}
