const std = @import("std");
const index = @import("index.zig");
const mask = @import("mask.zig");
const match = @import("match.zig");
const search = @import("search.zig");
const scan = @import("scan.zig");
const file_index = @import("file_index.zig");
const assert = std.debug.assert;
const t = std.testing;

const seed_count: u64 = 400;
const name_alphabet = "abcdAB01._-";
const max_path_bytes = 4096;

fn isSubsequenceFold(hay: []const u8, needle: []const u8) bool {
    var matched: usize = 0;
    for (hay) |c| {
        if (matched == needle.len) break;
        if (std.ascii.toLower(c) == needle[matched]) matched += 1;
    }
    return matched == needle.len;
}

fn randomText(r: std.Random, buf: []u8, alphabet: []const u8, len_min: usize) []u8 {
    assert(buf.len >= len_min);
    assert(alphabet.len > 0);
    const len = r.intRangeAtMost(usize, len_min, buf.len);
    for (buf[0..len]) |*c| c.* = alphabet[r.uintLessThan(usize, alphabet.len)];
    return buf[0..len];
}

fn randomSubsequenceLower(r: std.Random, buf: []u8, source: []const u8) []u8 {
    assert(buf.len > 0);
    var len: usize = 0;
    for (source) |c| {
        if (len == buf.len) break;
        if (r.uintLessThan(u8, 3) == 0) {
            buf[len] = std.ascii.toLower(c);
            len += 1;
        }
    }
    return buf[0..len];
}

test "#69: the mask prefilter never rejects a name the matcher accepts, and the matcher accepts exactly the subsequences" {
    var prng = std.Random.DefaultPrng.init(69);
    const r = prng.random();
    var hay_buf: [24]u8 = undefined;
    var needle_buf: [12]u8 = undefined;
    for (0..seed_count * 50) |_| {
        const hay = randomText(r, &hay_buf, "aAbBzZ0189.-_/ ", 0);
        const needle = if (r.boolean())
            randomSubsequenceLower(r, &needle_buf, hay)
        else
            randomText(r, &needle_buf, "abz0189.-_/ ", 0);
        const name_start = r.uintLessThan(usize, hay.len + 1);
        const subsequence = isSubsequenceFold(hay, needle);
        try t.expectEqual(subsequence, match.score(hay, needle, name_start) != null);
        if (subsequence) try t.expectEqual(mask.of(needle), mask.of(hay) & mask.of(needle));
    }
}

fn randomIndex(r: std.Random, b: *index.Builder) !void {
    const entry_count = r.intRangeAtMost(u32, 1, 120);
    var dirs: [120]u32 = undefined;
    var dir_count: usize = 0;
    var name_buf: [8]u8 = undefined;
    for (0..entry_count) |_| {
        const parent = if (dir_count == 0 or r.uintLessThan(u8, 4) == 0)
            index.no_parent
        else
            dirs[r.uintLessThan(usize, dir_count)];
        const is_dir = r.uintLessThan(u8, 3) == 0;
        const id = try b.add(parent, randomText(r, &name_buf, name_alphabet, 1), .{ .dir = is_dir });
        if (is_dir) {
            dirs[dir_count] = id;
            dir_count += 1;
        }
    }
    assert(b.count() == entry_count);
    assert(dir_count <= entry_count);
}

const Terms = struct {
    text_buf: [96]u8 = undefined,
    text_len: usize = 0,
    terms: [3][]const u8 = undefined,
    count: usize = 0,

    fn text(q: *const Terms) []const u8 {
        return q.text_buf[0..q.text_len];
    }
};

fn randomQuery(r: std.Random, v: *const index.View, q: *Terms) void {
    assert(v.count() > 0);
    var path_buf: [max_path_bytes]u8 = undefined;
    var term_buf: [12]u8 = undefined;
    const wanted = r.intRangeAtMost(usize, 1, 3);
    for (0..wanted) |_| {
        const id = r.uintLessThan(u32, v.count());
        const term = if (r.uintLessThan(u8, 4) == 0)
            randomText(r, &term_buf, "abcd01._-/", 1)
        else
            randomSubsequenceLower(r, &term_buf, v.relativePath(id, &path_buf).?);
        if (term.len == 0 or std.mem.indexOfScalar(u8, term, ' ') != null) continue;
        if (q.count > 0) {
            q.text_buf[q.text_len] = ' ';
            q.text_len += 1;
        }
        @memcpy(q.text_buf[q.text_len..][0..term.len], term);
        q.terms[q.count] = q.text_buf[q.text_len..][0..term.len];
        q.text_len += term.len;
        q.count += 1;
    }
    assert(q.count <= wanted);
}

fn matchesEveryTerm(v: *const index.View, id: u32, q: *const Terms) bool {
    var path_buf: [max_path_bytes]u8 = undefined;
    const path = v.relativePath(id, &path_buf).?;
    const name = v.name(id);
    for (q.terms[0..q.count]) |term| {
        const has_slash = std.mem.indexOfScalar(u8, term, '/') != null;
        if (!has_slash and isSubsequenceFold(name, term)) continue;
        if (!isSubsequenceFold(path, term)) return false;
    }
    return true;
}

test "#39: every search hit matches every query term, and no matching entry is dropped while room remains" {
    for (0..seed_count) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var b = index.Builder.init(t.allocator);
        defer b.deinit();
        try randomIndex(r, &b);
        const v = b.view();
        var q: Terms = .{};
        randomQuery(r, &v, &q);
        if (q.count == 0) continue;

        var hits_buf: [16]search.Hit = undefined;
        const hits = hits_buf[0..r.intRangeAtMost(usize, 1, hits_buf.len)];
        const hit_count = search.search(&v, q.text(), hits);
        var matching_count: usize = 0;
        for (0..v.count()) |id| matching_count += @intFromBool(matchesEveryTerm(&v, @intCast(id), &q));
        for (hits[0..hit_count], 0..) |hit, i| {
            try t.expect(matchesEveryTerm(&v, hit.id, &q));
            for (hits[0..i]) |earlier| try t.expect(earlier.id != hit.id);
        }
        try t.expectEqual(@min(matching_count, hits.len), hit_count);
    }
}

const RebuildProbe = struct {
    fi: *file_index.FileIndex = undefined,
    active: std.atomic.Value(u32) = .init(0),
    active_max: std.atomic.Value(u32) = .init(0),
    idle_scans: std.atomic.Value(u32) = .init(0),
    failures: std.atomic.Value(u32) = .init(0),

    fn run(ctx: ?*anyopaque, b: *index.Builder, root: []const u8) anyerror!void {
        const p: *RebuildProbe = @ptrCast(@alignCast(ctx));
        if (!p.fi.busy()) _ = p.idle_scans.fetchAdd(1, .seq_cst);
        const now_active = p.active.fetchAdd(1, .seq_cst) + 1;
        _ = p.active_max.fetchMax(now_active, .seq_cst);
        for (0..64) |_| std.Thread.yield() catch {};
        try b.setRoot(root);
        _ = try b.add(index.no_parent, "only", .{});
        _ = p.active.fetchSub(1, .seq_cst);
    }

    fn ready(ctx: ?*anyopaque, outcome: file_index.Outcome) void {
        const p: *RebuildProbe = @ptrCast(@alignCast(ctx));
        if (outcome == .failed) _ = p.failures.fetchAdd(1, .seq_cst);
    }
};

fn countTempFiles(dir: []const u8) !u32 {
    var listing = index.Builder.init(t.allocator);
    defer listing.deinit();
    try scan.scan(&listing, dir, .{ .skip_hidden = false, .max_depth = 1 });
    var temps: u32 = 0;
    for (0..listing.count()) |i| temps += @intFromBool(std.mem.endsWith(u8, listing.name(@intCast(i)), ".tmp"));
    return temps;
}

test "a9dd14c: overlapping rebuild requests never run two scans at once or report idle mid-scan, and leave no temp file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/names.flix", .{root});
    var prng = std.Random.DefaultPrng.init(0xa9dd14c);
    const r = prng.random();
    for (0..24) |_| {
        var probe: RebuildProbe = .{};
        var fi = try file_index.FileIndex.open(t.allocator, path, root, .{ .ctx = &probe, .run = RebuildProbe.run });
        defer fi.close();
        probe.fi = &fi;
        const notify: file_index.Notify = .{ .ctx = &probe, .ready = RebuildProbe.ready };
        var threads: [8]std.Thread = undefined;
        const thread_count = r.intRangeAtMost(usize, 2, threads.len);
        for (threads[0..thread_count]) |*th| th.* = try std.Thread.spawn(.{}, file_index.FileIndex.rebuild, .{ &fi, notify });
        for (threads[0..thread_count]) |th| th.join();

        try t.expectEqual(@as(u32, 1), probe.active_max.load(.seq_cst));
        try t.expectEqual(@as(u32, 0), probe.idle_scans.load(.seq_cst));
        try t.expectEqual(@as(u32, 0), probe.failures.load(.seq_cst));
        try t.expect(!fi.busy());
        try t.expect(fi.adopt());
        try t.expectEqual(@as(u32, 1), fi.view().?.count());
        try t.expectEqual(@as(u32, 0), try countTempFiles(root));
    }
}
