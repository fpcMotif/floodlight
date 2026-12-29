//! Measures floodlight's clipboard store on the copies `core/clips_bench.blood` makes up.
const std = @import("std");
const clipboard = @import("clipboard");

const copies = 5000;
const rounds = 50;
const first_page = 16;
const clock: f64 = 1_800_000_000;
const words = [_][]const u8{
    "meeting", "budget", "invoice", "river",  "copper", "window", "ticket", "garden", "museum", "signal", "harbor", "pencil",
    "lantern", "marble", "saddle",  "violin", "walnut", "yellow", "anchor", "basket", "candle", "dragon", "engine", "falcon",
};

const Rolls = struct {
    state: u64,
    fn next(r: *Rolls, sides: u64) u64 {
        r.state = r.state *% 6364136223846793005 +% 1442695040888963407;
        return (r.state >> 33) % sides;
    }
};

fn textAt(buf: *[32_000]u8, i: u64) ![]const u8 {
    var r: Rolls = .{ .state = i * 2_654_435_761 + 99 };
    const a = words[r.next(24)];
    const b = words[r.next(24)];
    return switch (r.next(10)) {
        0 => std.fmt.bufPrint(buf, "https://{s}.example.com/{s}/{d}", .{ a, b, i }),
        1 => std.fmt.bufPrint(buf, "#{d}", .{100_000 + i}),
        2 => std.fmt.bufPrint(buf, "/Users/shared/{s}/{s}-{d}.txt", .{ a, b, i }),
        3 => std.fmt.bufPrint(buf, "const {s} = {s}({d});", .{ a, b, i }),
        else => blk: {
            var len = (try std.fmt.bufPrint(buf, "Note {d}", .{i})).len;
            const most = if (i % 50 == 0) 30_000 else 20 + r.next(400);
            while (len < most) {
                const w = words[r.next(24)];
                buf[len] = ' ';
                @memcpy(buf[len + 1 ..][0..w.len], w);
                len += w.len + 1;
            }
            break :blk buf[0..len];
        },
    };
}

fn at(i: u64) f64 {
    return clock + @as(f64, @floatFromInt(i));
}

fn fill(store: *clipboard.Store) !void {
    var buf: [32_000]u8 = undefined;
    var name: [32]u8 = undefined;
    // Each picture has bytes of its own, as large as Bloodlight's are said to be.
    var png: [40_000]u8 = @splat(1);
    const thumbnail: [6_000]u8 = @splat(2);
    for (0..copies) |i| {
        if (i % 25 == 24) {
            std.mem.writeInt(u64, png[0..8], i, .little);
            const image: clipboard.Capture.Image = .{ .name = try std.fmt.bufPrint(&name, "Screenshot {d}", .{i}), .png = &png, .thumbnail = &thumbnail, .width = 1024, .height = 768 };
            _ = try store.add(.{ .image = image }, "com.example.shots", "Shots", at(i));
        } else _ = try store.add(.{ .text = try textAt(&buf, i) }, "com.example.browser", "Browser", at(i));
    }
    // The same three copies that Bloodlight pins; ids start at 1.
    for ([_]i64{ 101, 2001, 4001 }) |id| try store.togglePin(id, at(copies) + @as(f64, @floatFromInt(id)) / 1e6);
}

fn now() u64 {
    var ts: std.posix.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn bench(gpa: std.mem.Allocator, store: *clipboard.Store, queries: []const [:0]const u8) !void {
    // The window keeps its list's memory between keystrokes, and so does this.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (queries) |q| {
        var took: [rounds]u64 = undefined;
        var hits: usize = 0;
        for (&took) |*t| {
            const a = now();
            _ = arena.reset(.retain_capacity);
            const list = try store.list(arena.allocator(), q);
            for (list[0..@min(list.len, first_page)]) |*e| std.mem.doNotOptimizeAway(e.title(arena.allocator()));
            hits = list.len;
            t.* = now() - a;
        }
        std.mem.sort(u64, &took, {}, std.sort.asc(u64));
        std.debug.print("query={s} hits={d} p50_ms={d:.3} max_ms={d:.3}\n", .{ q, hits, ms(took[rounds / 2]), ms(took[rounds - 1]) });
    }
    var took: [200]u64 = undefined;
    var name: [64]u8 = undefined;
    for (&took, 0..) |*t, i| {
        const text = try std.fmt.bufPrint(&name, "Another note {d}", .{i});
        const a = now();
        _ = try store.add(.{ .text = text }, "com.example.browser", "Browser", at(copies + 10 + i));
        t.* = now() - a;
    }
    std.mem.sort(u64, &took, {}, std.sort.asc(u64));
    std.debug.print("add p50_ms={d:.3} max_ms={d:.3}\n", .{ ms(took[100]), ms(took[199]) });
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.Usage;
    const db = try std.fmt.allocPrintSentinel(gpa, "{s}/clipboard.sqlite3", .{args[2]}, 0);
    const images = try std.fmt.allocPrint(gpa, "{s}/clipboard-images", .{args[2]});
    const start = now();
    var store = try clipboard.Store.open(db, images);
    defer store.close();
    if (std.mem.eql(u8, args[1], "fill")) return fill(&store);
    if (std.mem.eql(u8, args[1], "bench")) {
        try store.prune(at(copies), clipboard.retention_days);
        std.debug.print("open_ms={d:.3}\n", .{ms(now() - start)});
        try bench(gpa, &store, args[3..]);
    } else for (args[3..]) |q| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (try store.list(arena.allocator(), q)) |*e|
            std.debug.print("{s}\t{d}\t{s}\n", .{ q, std.hash.Crc32.hash(e.text), e.source_name });
    }
}
