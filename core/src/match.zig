//! Fuzzy subsequence scoring over one haystack, in two linear passes.
//!
//! The shape is fzf's v1 algorithm: a forward pass finds where the first full
//! match ends, a backward pass from there finds the tightest start, and only
//! that window is scored. It is not the optimal alignment (that is fzf v2's
//! O(n·m) table), but a launcher scores hundreds of thousands of names per
//! keystroke and the window is right for names, which is what people type.

const std = @import("std");
const assert = std.debug.assert;

pub const score_match: i32 = 16;
pub const bonus_boundary: i32 = 8;
pub const bonus_name_start: i32 = 12;
pub const bonus_camel: i32 = 7;
pub const bonus_consecutive: i32 = 5;
pub const bonus_in_name: i32 = 3;
pub const penalty_gap_start: i32 = 3;
pub const penalty_gap_extend: i32 = 1;
pub const bonus_exact_name: i32 = 120;
pub const bonus_name_prefix: i32 = 40;

inline fn isSeparator(c: u8) bool {
    return switch (c) {
        '/', '-', '_', '.', ' ' => true,
        else => false,
    };
}

const Window = struct {
    start: usize,
    end: usize,
};

fn findWindow(hay: []const u8, needle: []const u8) ?Window {
    assert(needle.len > 0);
    assert(needle.len <= hay.len);

    var j: usize = 0;
    var first: usize = 0;
    var end: usize = 0;
    for (hay, 0..) |c, i| {
        if (std.ascii.toLower(c) == needle[j]) {
            if (j == 0) first = i;
            j += 1;
            if (j == needle.len) {
                end = i;
                break;
            }
        }
    } else return null;

    // Walk back from the end so the window starts at the last possible
    // place: "abc" in "a_xx_abc" scores the tight "abc", not the spread one.
    var start = first;
    if (needle.len > 1) {
        j = needle.len;
        var i = end + 1;
        while (i > 0) {
            i -= 1;
            if (std.ascii.toLower(hay[i]) == needle[j - 1]) {
                j -= 1;
                if (j == 0) {
                    start = i;
                    break;
                }
            }
        }
    }
    assert(start <= end);
    assert(end < hay.len);
    return .{ .start = start, .end = end };
}

pub const Scored = struct {
    score: i32,
    end: usize,
};

/// `needle` must already be lowercase. `name_start` is where the last path
/// component begins inside `hay` (0 when `hay` is the name itself), so a
/// match inside the file name outranks the same letters spread across
/// directories.
pub fn score(hay: []const u8, needle: []const u8, name_start: usize) ?i32 {
    const res = scoreWithEnd(hay, needle, name_start) orelse return null;
    return res.score;
}

/// Same as `score`, also returning the earliest index `end` where the forward
/// subsequence match completed (0 when `needle.len == 0`).
pub fn scoreWithEnd(hay: []const u8, needle: []const u8, name_start: usize) ?Scored {
    assert(name_start <= hay.len);
    if (needle.len == 0) return .{ .score = 0, .end = 0 };
    if (needle.len > hay.len) return null;

    const win = findWindow(hay, needle) orelse return null;
    var total: i32 = 0;
    var prev_match: ?usize = null;
    var j: usize = 0;
    var k = win.start;
    while (k <= win.end) : (k += 1) {
        const c = hay[k];
        if (std.ascii.toLower(c) != needle[j]) continue;

        var bonus: i32 = 0;
        if (k == name_start) {
            bonus = bonus_name_start;
        } else if (k == 0 or isSeparator(hay[k - 1])) {
            bonus = bonus_boundary;
        } else if (std.ascii.isUpper(c) and std.ascii.isLower(hay[k - 1])) {
            bonus = bonus_camel;
        }
        if (j == 0) bonus *= 2;

        var s = score_match + bonus;
        if (k >= name_start) s += bonus_in_name;
        if (prev_match) |p| {
            const gap = k - p - 1;
            if (gap == 0) {
                s += bonus_consecutive;
            } else {
                const g: i32 = @intCast(@min(gap, 32));
                s -= penalty_gap_start + (g - 1) * penalty_gap_extend;
            }
        }
        total += s;
        prev_match = k;
        j += 1;
        if (j == needle.len) break;
    }
    assert(j == needle.len);

    const name = hay[name_start..];
    if (name.len >= needle.len and startsWithFold(name, needle)) {
        total += if (name.len == needle.len or name[needle.len] == '.')
            bonus_exact_name
        else
            bonus_name_prefix;
    }
    return .{ .score = total, .end = win.end };
}

/// The most a first matched character can earn: a name start, doubled.
const first_max = score_match + 2 * bonus_name_start + bonus_in_name;
/// The most any later character can earn: a boundary plus a run.
const next_max = score_match + bonus_boundary + bonus_in_name + bonus_consecutive;
/// A first character anywhere in the name except position 0 can at most sit on a boundary.
const first_inner_max = score_match + 2 * bonus_boundary + bonus_in_name;
/// A first character before `name_start` gets no `bonus_in_name` and at most a boundary.
const first_dir_max = score_match + 2 * bonus_boundary;
/// Extra bonus when a single later character in a slash term lands on `name_start` consecutively.
const next_name_start_delta = bonus_name_start - bonus_boundary;

comptime {
    assert(first_max > first_inner_max);
    assert(first_inner_max > first_dir_max);
    assert(bonus_exact_name > bonus_name_prefix);
    assert(bonus_name_start > bonus_boundary);
    assert(bonus_name_start - bonus_boundary - penalty_gap_start - bonus_consecutive <= 0);
}

/// No `score(name, needle, 0)` can exceed this. Search compares it with the
/// worst hit it is keeping, so a candidate that cannot place is rejected on a
/// prefix compare instead of a full scoring pass.
pub fn upperBound(name: []const u8, needle: []const u8) i32 {
    if (needle.len == 0) return 0;
    const rest: i32 = @intCast((needle.len - 1) * next_max);
    if (name.len >= needle.len and startsWithFold(name, needle)) {
        const suffix_bonus = if (name.len == needle.len or name[needle.len] == '.')
            bonus_exact_name
        else
            bonus_name_prefix;
        return first_max + rest + suffix_bonus;
    }
    return first_inner_max + rest;
}

/// Bound for a bare term (no `/`) that missed `score(name, term, 0)` and falls
/// back to a full path whose component before `name` ends with `/`. Neither
/// exact-name nor prefix bonuses are reachable, `j == 0` must land before
/// `name_start`, and any match at `name_start` must have a gap of at least 1.
pub fn upperBoundPathOnly(needle_len: usize) i32 {
    if (needle_len == 0) return 0;
    return first_dir_max + @as(i32, @intCast((needle_len - 1) * next_max));
}

/// Bound for a term containing `/` matched against a relative path. Neither
/// exact-name nor prefix bonuses are reachable, `j == 0` must land before
/// `name_start`, and at most one later character can land on `name_start`.
pub fn upperBoundSlash(needle_len: usize) i32 {
    if (needle_len == 0) return 0;
    if (needle_len == 1) return first_dir_max;
    return first_dir_max + @as(i32, @intCast((needle_len - 1) * next_max)) + next_name_start_delta;
}

/// The bound for a match anywhere in a path, where the name-start bonus and
/// the prefix bonus are both still reachable.
pub fn upperBoundAnywhere(needle_len: usize) i32 {
    if (needle_len == 0) return 0;
    return first_max + @as(i32, @intCast((needle_len - 1) * next_max)) + bonus_exact_name;
}

pub fn startsWithFold(hay: []const u8, needle: []const u8) bool {
    for (needle, 0..) |n, idx| {
        if (std.ascii.toLower(hay[idx]) != n) return false;
    }
    return true;
}

/// True when lowercase `needle` occurs as a case-insensitive subsequence of `hay`.
pub fn isSubsequenceFold(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    var j: usize = 0;
    for (hay) |c| {
        if (std.ascii.toLower(c) == needle[j]) {
            j += 1;
            if (j == needle.len) return true;
        }
    }
    return false;
}

const t = std.testing;

test "subsequence required" {
    try t.expect(score("readme.md", "rdm", 0) != null);
    try t.expect(score("readme.md", "xyz", 0) == null);
    try t.expect(score("ab", "abc", 0) == null);
}

test "case insensitive" {
    try t.expect(score("ReadMe.MD", "readme", 0) != null);
}

test "exact name beats prefix beats scatter" {
    const exact = score("notes.txt", "notes", 0).?;
    const prefix = score("notesbook.txt", "notes", 0).?;
    const scatter = score("n_o_t_e_s.txt", "notes", 0).?;
    try t.expect(exact > prefix);
    try t.expect(prefix > scatter);
}

test "match in name beats match in directory" {
    const in_name = score("src/budget.xlsx", "budget", 4).?;
    const in_dir = score("budget/q3.xlsx", "budget", 7).?;
    try t.expect(in_name > in_dir);
}

test "consecutive beats scattered" {
    const tight = score("xxabcxx", "abc", 0).?;
    const loose = score("xaxbxcx", "abc", 0).?;
    try t.expect(tight > loose);
}

test "backward pass tightens the window" {
    // Forward alone would start at the first `a` and pay for the gap.
    const s = score("axxxxabc", "abc", 0).?;
    const plain = score("xxxxxabc", "abc", 0).?;
    try t.expectEqual(plain, s);
}

test "upper bounds hold" {
    const cases = [_][2][]const u8{
        .{ "readme.md", "readme" }, .{ "readme", "readme" },   .{ "xreadme", "readme" },
        .{ "r_e_a_d", "read" },     .{ "MyReadMe", "readme" }, .{ "a", "a" },
        .{ "abc-abc", "abc" },      .{ "x.y.z", "xyz" },
    };
    for (cases) |c| {
        const s = score(c[0], c[1], 0).?;
        try t.expect(s <= upperBound(c[0], c[1]));
        try t.expect(s <= upperBoundAnywhere(c[1].len));
    }
    const p = score("docs/readme/x.txt", "readme", 13).?;
    try t.expect(p <= upperBoundAnywhere(6));
}

test "word boundary beats mid-word" {
    const boundary = score("my-app", "app", 0).?;
    const mid = score("mapping", "app", 0).?;
    try t.expect(boundary > mid);
}

test "context-aware upper bounds hold for exact, prefix, slash, and path-only fallbacks" {
    // Exact name vs prefix-only vs non-prefix ordering and soundness.
    try t.expect(upperBound("readme", "readme") > upperBound("readme_v2", "readme"));
    try t.expect(upperBound("readme.md", "readme") == upperBound("readme", "readme"));
    try t.expect(upperBound("readme_v2", "readme") > upperBound("xreadme", "readme"));
    try t.expect(upperBoundPathOnly(6) < upperBoundAnywhere(6));
    try t.expect(upperBoundSlash(6) < upperBoundAnywhere(6));

    const name_cases = [_][2][]const u8{
        .{ "readme", "readme" },
        .{ "readme.md", "readme" },
        .{ "readme_notes.txt", "readme" },
        .{ "ReadMeExtra", "readme" },
        .{ "a_b_c", "ac" },
        .{ "axb", "ab" },
        .{ "a-b-c", "a-b" },
    };
    for (name_cases) |c| {
        const s = score(c[0], c[1], 0).?;
        try t.expect(s <= upperBound(c[0], c[1]));
    }

    // Path-only fallback cases (bare term misses name, matches full path).
    const path_only_cases = [_]struct { hay: []const u8, needle: []const u8, name_start: usize }{
        .{ .hay = "docs/readme/x.txt", .needle = "readme", .name_start = 12 },
        .{ .hay = "doc/tax.txt", .needle = "dt", .name_start = 4 },
        .{ .hay = "a/b", .needle = "a", .name_start = 2 },
        .{ .hay = "d/o/c_file", .needle = "doc", .name_start = 4 },
        .{ .hay = "src/my-lib/AlphaBeta.zig", .needle = "libab", .name_start = 11 },
    };
    for (path_only_cases) |c| {
        try t.expect(score(c.hay[c.name_start..], c.needle, 0) == null);
        const s = score(c.hay, c.needle, c.name_start).?;
        try t.expect(s <= upperBoundPathOnly(c.needle.len));
    }

    // Slash term cases including consecutive match across `/` into `name_start`.
    const slash_cases = [_]struct { hay: []const u8, needle: []const u8, name_start: usize }{
        .{ .hay = "lib/x", .needle = "lib/x", .name_start = 4 },
        .{ .hay = "/f", .needle = "/f", .name_start = 1 },
        .{ .hay = "a/f", .needle = "/", .name_start = 2 },
        .{ .hay = "a/b/c", .needle = "a/b/c", .name_start = 4 },
        .{ .hay = "a/b/c", .needle = "a//c", .name_start = 4 },
        .{ .hay = "lib/sub/x_file.zig", .needle = "lib/x", .name_start = 8 },
    };
    for (slash_cases) |c| {
        const s = score(c.hay, c.needle, c.name_start).?;
        try t.expect(s <= upperBoundSlash(c.needle.len));
    }
}

test "isSubsequenceFold matches case-insensitively" {
    try t.expect(isSubsequenceFold("Documents/Tax", ""));
    try t.expect(isSubsequenceFold("Documents/Tax", "doc/t"));
    try t.expect(!isSubsequenceFold("src/build/internal", "lib"));
}
