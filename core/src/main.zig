//! `nscore`: build, query, and measure an index from the command line.
//!
//!   nscore index <root> <out.flix>
//!   nscore search <in.flix> <query...>
//!   nscore bench <in.flix> [query ...]
//!   nscore synth <out.flix> <count>
//!
//! `bench` exists so a latency or memory claim about the engine is a number
//! someone can reproduce, not a sentence in an issue.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");
const index = core.index;
const search = core.search;
const sys = core.sys;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buf: [16 * 1024]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    const out = &fw.interface;
    try run(gpa, out, args);
    try out.flush();
}

fn run(gpa: std.mem.Allocator, out: *std.Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 3) return usage(out);
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "index") and args.len == 4) {
        return cmdIndex(gpa, out, args[2], args[3]);
    }
    if (std.mem.eql(u8, cmd, "search") and args.len >= 4) {
        return cmdSearch(gpa, out, args[2], args[3..]);
    }
    if (std.mem.eql(u8, cmd, "bench")) return cmdBench(gpa, out, args[2], args[3..]);
    if (std.mem.eql(u8, cmd, "synth") and args.len == 4) {
        return cmdSynth(gpa, out, args[2], args[3], .scan);
    }
    const scatter_flag = args.len == 5 and std.mem.eql(u8, args[4], "--scatter");
    if (std.mem.eql(u8, cmd, "synth") and scatter_flag) {
        return cmdSynth(gpa, out, args[2], args[3], .scattered);
    }
    return usage(out);
}

fn usage(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\usage:
        \\  nscore index <root> <out.flix>
        \\  nscore search <in.flix> <query...>
        \\  nscore bench <in.flix> [query ...]
        \\  nscore synth <out.flix> <count> [--scatter]
        \\
    );
}

fn cmdIndex(gpa: std.mem.Allocator, out: *std.Io.Writer, root: []const u8, path: []const u8) !void {
    var b = index.Builder.init(gpa);
    defer b.deinit();
    var timer = Timer.begin();
    try core.scan.scan(&b, root, .{});
    const scan_ns = timer.lap();
    try b.writeFile(sys.cwd, path);
    const write_ns = timer.read();
    const size = try fileSize(path);
    try out.print(
        "entries={d} scan_ms={d:.1} write_ms={d:.1} file_bytes={d} bytes_per_entry={d:.1}\n",
        .{
            b.count(),
            ms(scan_ns),
            ms(write_ns),
            size,
            @as(f64, @floatFromInt(size)) / @as(f64, @floatFromInt(@max(1, b.count()))),
        },
    );
}

fn cmdSearch(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    path: []const u8,
    words: []const [:0]const u8,
) !void {
    var m = try index.Mapped.open(sys.cwd, path);
    defer m.close();

    const q = try std.mem.join(gpa, " ", @ptrCast(words));
    defer gpa.free(q);

    var hits: [20]search.Hit = undefined;
    var timer = Timer.begin();
    const n = search.search(&m.view, q, &hits);
    const ns = timer.read();
    var buf: [4096]u8 = undefined;
    for (hits[0..n]) |h| {
        try out.print("{d:>6}  {s}\n", .{ h.score, m.view.relativePath(h.id, &buf) orelse "?" });
    }
    try out.print("-- {d} hits in {d:.3} ms over {d} entries\n", .{ n, ms(ns), m.view.count() });
}

const default_queries = [_][]const u8{
    "r",        "re",   "rea",   "read", "readme",  "pkg",
    "main.zig", "conf", "lib/x", "zzzq", "doc tax", "png",
};

fn cmdBench(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    path: []const u8,
    given: []const [:0]const u8,
) !void {
    const rss_before = residentBytes();
    var timer = Timer.begin();
    var m = try index.Mapped.open(sys.cwd, path);
    defer m.close();
    const open_ns = timer.read();

    var queries: std.ArrayList([]const u8) = .empty;
    defer queries.deinit(gpa);
    if (given.len == 0) {
        try queries.appendSlice(gpa, &default_queries);
    } else for (given) |g| try queries.append(gpa, g);

    // One untimed pass faults the mapping in, so the numbers below are the
    // warm, every-keystroke cost rather than first-touch disk reads.
    var hits: [60]search.Hit = undefined;
    for (queries.items) |q| {
        _ = search.searchSingleThread(&m.view, q, &hits);
        _ = search.search(&m.view, q, &hits);
    }

    const runs = 50;
    var single_samples: [runs]u64 = undefined;
    var par_samples: [runs]u64 = undefined;
    try out.print("entries={d} open_us={d:.1}\n", .{ m.view.count(), us(open_ns) });
    for (queries.items) |q| {
        var n_single: usize = 0;
        var n_par: usize = 0;
        for (&single_samples, &par_samples) |*s1, *sp| {
            timer.reset();
            n_single = search.searchSingleThread(&m.view, q, &hits);
            s1.* = timer.read();

            timer.reset();
            n_par = search.search(&m.view, q, &hits);
            sp.* = timer.read();
            if (n_single != n_par) return error.SearchMismatch;
        }
        std.sort.pdq(u64, &single_samples, {}, std.sort.asc(u64));
        std.sort.pdq(u64, &par_samples, {}, std.sort.asc(u64));
        const p50_1t = us(single_samples[@divFloor(runs, 2)]);
        const p99_1t = us(single_samples[runs - 1]);
        const p50_par = us(par_samples[@divFloor(runs, 2)]);
        const p99_par = us(par_samples[runs - 1]);
        const speedup = if (p50_par > 0) p50_1t / p50_par else 0;
        try out.print(
            "query={s: <10} hits={d: >2} 1t_p50_us={d: >8.1} 1t_p99_us={d: >8.1}" ++
                " par_p50_us={d: >8.1} par_p99_us={d: >8.1} speedup={d: >4.2}x\n",
            .{ q, n_par, p50_1t, p99_1t, p50_par, p99_par, speedup },
        );
    }
    const rss_after = residentBytes();
    try out.writeAll("rss_before_open_kb=");
    try writeKb(out, rss_before);
    try out.writeAll(" rss_after_bench_kb=");
    try writeKb(out, rss_after);
    try out.print(" index_mapped_kb={d}\n", .{@divFloor(m.bytes.len, 1024)});
}

fn writeKb(out: *std.Io.Writer, bytes: ?usize) !void {
    if (bytes) |b| {
        try out.print("{d}", .{@divFloor(b, 1024)});
    } else {
        try out.writeAll("unavailable");
    }
}

/// A deterministic tree shaped like a home folder: a few wide directories,
/// a long tail of deep ones, names drawn from words people actually type.
fn cmdSynth(
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    path: []const u8,
    count_text: []const u8,
    order: index.SyntheticOrder,
) !void {
    const want = try std.fmt.parseInt(u32, count_text, 10);
    const written = try index.writeSynthetic(gpa, path, "/Users/synthetic", want, order);
    const size = try fileSize(path);
    try out.print("entries={d} file_bytes={d}\n", .{ written, size });
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e3;
}

const Timer = struct {
    start: u64,

    fn begin() Timer {
        return .{ .start = sys.monotonicNs() };
    }

    fn read(t: *const Timer) u64 {
        return sys.monotonicNs() - t.start;
    }

    fn lap(t: *Timer) u64 {
        const now = sys.monotonicNs();
        defer t.start = now;
        return now - t.start;
    }

    fn reset(t: *Timer) void {
        t.start = sys.monotonicNs();
    }
};

fn fileSize(path: []const u8) !u64 {
    const fd = try sys.openat(sys.cwd, path, .read);
    defer sys.close(fd);
    return sys.size(fd);
}

/// Current resident set, not the peak: the peak would include whatever the
/// argument parsing and the first search touched and forgot. Null when the
/// system would not report it, so bench never prints a made-up zero.
fn residentBytes() ?usize {
    switch (builtin.os.tag) {
        .linux => {
            var buf: [256]u8 = undefined;
            const fd = sys.openat(sys.cwd, "/proc/self/statm", .read) catch return null;
            defer sys.close(fd);
            const n = std.posix.read(fd, &buf) catch return null;
            var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
            _ = it.next();
            const tok = it.next() orelse return null;
            const pages = std.fmt.parseInt(usize, tok, 10) catch return null;
            return pages * std.heap.pageSize();
        },
        .macos => {
            var info: std.c.mach_task_basic_info = undefined;
            var count = std.c.MACH.TASK.BASIC.INFO_COUNT;
            const rc = std.c.task_info(
                std.c.mach_task_self(),
                std.c.MACH.TASK.BASIC.INFO,
                @ptrCast(&info),
                &count,
            );
            if (rc != 0) return null;
            return @intCast(info.resident_size);
        },
        else => return null,
    }
}
