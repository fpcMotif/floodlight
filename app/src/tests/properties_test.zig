const std = @import("std");
const clipboard = @import("../clipboard.zig");
const h = @import("helpers.zig");
const assert = std.debug.assert;
const t = std.testing;

const seed_count: u64 = 200;

fn randomCase(r: std.Random, buf: []u8, ext: []const u8) []u8 {
    assert(buf.len >= ext.len);
    assert(ext.len > 0);
    for (ext, buf[0..ext.len]) |c, *out| out.* = if (r.boolean()) std.ascii.toUpper(c) else c;
    return buf[0..ext.len];
}

test "85fe6a1: every image and video extension classifies as Image or Video in any case, and .ts stays Source Code" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var prng = std.Random.DefaultPrng.init(0x85fe6a1);
    const r = prng.random();
    const sets = [_]struct { []const u8, []const []const u8 }{
        .{ "Image", &clipboard.board_image_extensions },
        .{ "Video", &clipboard.video_extensions },
    };
    var ext_buf: [16]u8 = undefined;
    var path_buf: [64]u8 = undefined;
    for (0..seed_count) |_| {
        for (sets) |set| for (set[1]) |ext| {
            const shown = randomCase(r, &ext_buf, ext);
            const path = try std.fmt.bufPrint(&path_buf, "/Users/me/{s}.{s}", .{ if (r.boolean()) "shot" else "a.b", shown });
            const want = if (std.ascii.eqlIgnoreCase(ext, "ts")) "Source Code" else set[0];
            try t.expectEqualStrings(want, clipboard.fileType(arena.allocator(), path, false));
        };
    }
}

const ModelEntry = struct {
    text: []const u8,
    created_at: f64,
    pinned_at: ?f64,
};

const Model = struct {
    entries: [64]ModelEntry = undefined,
    count: usize = 0,
    budget: @FieldType(clipboard.Store, "budget"),

    fn newest(m: *const Model, unpinned_only: bool) ?*const ModelEntry {
        var best: ?*const ModelEntry = null;
        for (m.entries[0..m.count]) |*e| {
            if (unpinned_only and e.pinned_at != null) continue;
            if (best == null or e.created_at > best.?.created_at) best = e;
        }
        return best;
    }

    fn repeats(m: *const Model, text: []const u8) bool {
        const last = m.newest(true) orelse m.newest(false) orelse return false;
        return std.mem.eql(u8, last.text, text);
    }

    fn remove(m: *Model, i: usize) void {
        assert(i < m.count);
        m.entries[i] = m.entries[m.count - 1];
        m.count -= 1;
    }

    fn oldestUnpinned(m: *const Model, skip_created_at: f64) ?usize {
        var best: ?usize = null;
        for (m.entries[0..m.count], 0..) |e, i| {
            if (e.pinned_at != null or e.created_at == skip_created_at) continue;
            if (best == null or e.created_at < m.entries[best.?].created_at) best = i;
        }
        return best;
    }

    fn add(m: *Model, text: []const u8, now: f64) bool {
        if (m.repeats(text)) return false;
        assert(m.count < m.entries.len);
        m.entries[m.count] = .{ .text = text, .created_at = now, .pinned_at = null };
        m.count += 1;
        var unpinned: usize = 0;
        for (m.entries[0..m.count]) |e| unpinned += @intFromBool(e.pinned_at == null);
        while (unpinned > m.budget.entries) : (unpinned -= 1) m.remove(m.oldestUnpinned(-1).?);
        while (m.bytes() > m.budget.bytes) m.remove(m.oldestUnpinned(now) orelse break);
        return true;
    }

    fn bytes(m: *const Model) u64 {
        var total: u64 = 0;
        for (m.entries[0..m.count]) |e| total += e.text.len;
        return total;
    }

    fn find(m: *Model, created_at: f64) usize {
        for (m.entries[0..m.count], 0..) |e, i| if (e.created_at == created_at) return i;
        unreachable;
    }

    fn boardOrder(_: void, a: ModelEntry, b: ModelEntry) bool {
        if (a.pinned_at) |ap| return if (b.pinned_at) |bp| ap < bp else true;
        if (b.pinned_at != null) return false;
        return a.created_at > b.created_at;
    }
};

fn expectStoreMatches(m: *Model, rows: []const clipboard.Entry) !void {
    std.sort.pdq(ModelEntry, m.entries[0..m.count], {}, Model.boardOrder);
    try t.expectEqual(m.count, rows.len);
    for (m.entries[0..m.count], rows) |want, got| {
        try t.expectEqual(want.created_at, got.created_at);
        try t.expectEqual(want.pinned_at, got.pinned_at);
        try t.expectEqualStrings(want.text, got.text);
    }
}

test "#75 and the repeat, pin, and budget fixes: random adds, pins, and deletes keep the store equal to its reference model" {
    const texts = [_][]const u8{ "a", "b", "cc", "ddd" };
    for (0..seed_count) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var ts = try h.TmpStore.init();
        defer ts.deinit();
        var store = try h.openMemory(&ts);
        defer store.close();
        store.budget = .{ .entries = r.intRangeAtMost(u32, 1, 6), .bytes = r.intRangeAtMost(u64, 3, 14) };
        var model: Model = .{ .budget = store.budget };
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var now: f64 = 100;
        for (0..40) |_| {
            _ = arena.reset(.retain_capacity);
            now += 1;
            const rows = try store.list(arena.allocator(), "");
            const op = r.uintLessThan(u8, 10);
            if (op < 6 or rows.len == 0) {
                const text = texts[r.uintLessThan(usize, texts.len)];
                try t.expectEqual(model.add(text, now), try store.add(.{ .text = text }, "", "Notes", now));
            } else {
                const row = rows[r.uintLessThan(usize, rows.len)];
                const i = model.find(row.created_at);
                if (op < 9) {
                    try store.togglePin(row.id, now);
                    model.entries[i].pinned_at = if (model.entries[i].pinned_at == null) now else null;
                } else {
                    try store.delete(row.id);
                    model.remove(i);
                }
            }
            try expectStoreMatches(&model, try store.list(arena.allocator(), ""));
        }
    }
}
