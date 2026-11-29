const std = @import("std");
const assert = std.debug.assert;

const usage = "usage: zig run scripts/bench_regression.zig -- ZIG BASE_DIR\n";
const metric_count_max = 64;
const metric_name_size_max = 128;
const round_count_max = 16;
const log_line_count_max = 4096;

const Metric = struct {
    name_buf: [metric_name_size_max]u8 = undefined,
    name_len: u32 = 0,
    gate: Gate = .fails_job,
    base_min_us: f64 = std.math.inf(f64),
    head_min_us: f64 = std.math.inf(f64),

    fn name(metric: *const Metric) []const u8 {
        return metric.name_buf[0..metric.name_len];
    }
};

const Side = enum { base, head };

const Gate = enum { fails_job, report_only };

const Tree = struct {
    side: Side,
    root: []const u8,
    nscore: []const u8,
    index: []const u8,
};

const Options = struct {
    rounds: u32,
    tolerance_pct: f64,
    floor_us: f64,
    entries: []const u8,
};

const Table = struct {
    metrics: [metric_count_max]Metric = undefined,
    count: u32 = 0,
};

const Status = enum { ok, regressed, improved, removed, added };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.debug.print(usage, .{});
        std.process.exit(2);
    }
    const zig_bin = args[1];
    assert(zig_bin.len > 0);

    const options = try readOptions(init.environ_map);
    const head_root = try std.process.currentPathAlloc(init.io, arena);
    const base_root = try std.fs.path.resolve(arena, &.{ head_root, args[2] });
    assert(!std.mem.eql(u8, head_root, base_root));

    var env_report_only = try init.environ_map.clone(arena);
    try env_report_only.put("CI", "1");

    const head = try prepareTree(arena, init.io, zig_bin, .head, head_root, &options);
    const base = prepareTree(arena, init.io, zig_bin, .base, base_root, &options) catch |err| {
        std.debug.print("bench-regression: base tree does not build ({t}); no baseline\n", .{err});
        return;
    };

    const table = try arena.create(Table);
    table.* = .{};
    var round: u32 = 0;
    while (round < options.rounds) : (round += 1) {
        const first, const second = if (round % 2 == 0) .{ &base, &head } else .{ &head, &base };
        try runTree(arena, init.io, zig_bin, &env_report_only, first, table);
        try runTree(arena, init.io, zig_bin, &env_report_only, second, table);
    }
    assert(round == options.rounds);

    var out_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const regressions = try report(&stdout_writer.interface, table, &options);
    try stdout_writer.interface.flush();
    if (regressions > 0) std.process.exit(1);
}

fn readOptions(env: *const std.process.Environ.Map) !Options {
    const rounds = try std.fmt.parseInt(u32, env.get("NANOSPOT_PERF_ROUNDS") orelse "3", 10);
    const tolerance_pct = try std.fmt.parseFloat(
        f64,
        env.get("NANOSPOT_PERF_TOLERANCE_PCT") orelse "20",
    );
    const floor_us = try std.fmt.parseFloat(f64, env.get("NANOSPOT_PERF_FLOOR_US") orelse "1");
    if (rounds == 0) return error.InvalidRounds;
    if (rounds > round_count_max) return error.InvalidRounds;
    if (tolerance_pct < 0) return error.InvalidTolerance;
    if (floor_us < 0) return error.InvalidFloor;
    return .{
        .rounds = rounds,
        .tolerance_pct = tolerance_pct,
        .floor_us = floor_us,
        .entries = env.get("NANOSPOT_PERF_ENTRIES") orelse "300000",
    };
}

fn prepareTree(
    arena: std.mem.Allocator,
    io: std.Io,
    zig_bin: []const u8,
    side: Side,
    root: []const u8,
    options: *const Options,
) !Tree {
    assert(root.len > 0);
    assert(options.entries.len > 0);
    const core_dir = try std.fs.path.join(arena, &.{ root, "core" });
    const prefix = try std.fs.path.join(arena, &.{ root, ".build/perf-core" });
    _ = try runLogged(arena, io, core_dir, null, &.{
        zig_bin, "build", "--release", "--prefix", prefix,
    });

    const tree: Tree = .{
        .side = side,
        .root = root,
        .nscore = try std.fs.path.join(arena, &.{ prefix, "bin/nscore" }),
        .index = try std.fs.path.join(arena, &.{ root, ".build/perf.flix" }),
    };
    _ = try runLogged(arena, io, root, null, &.{
        tree.nscore, "synth", tree.index, options.entries,
    });
    assert(tree.nscore.len > prefix.len);
    return tree;
}

fn runTree(
    arena: std.mem.Allocator,
    io: std.Io,
    zig_bin: []const u8,
    env: *const std.process.Environ.Map,
    tree: *const Tree,
    table: *Table,
) !void {
    assert(tree.root.len > 0);
    const count_before = table.count;
    const core_log = try runLogged(arena, io, tree.root, env, &.{
        tree.nscore, "bench", tree.index,
    });
    parseCoreLog(core_log, tree.side, table);

    const app_dir = try std.fs.path.join(arena, &.{ tree.root, "app" });
    const app_log = try runLogged(arena, io, app_dir, env, &.{
        zig_bin, "build", "bench", "--release",
    });
    parseAppLog(app_log, tree.side, table);
    assert(table.count >= count_before);
}

fn parseCoreLog(log: []const u8, side: Side, table: *Table) void {
    var lines = std.mem.splitScalar(u8, log, '\n');
    var line_index: u32 = 0;
    while (line_index < log_line_count_max) : (line_index += 1) {
        const line = lines.next() orelse break;
        if (!std.mem.startsWith(u8, line, "query=")) continue;
        const query_end = std.mem.indexOf(u8, line, " hits=") orelse continue;
        const query = std.mem.trim(u8, line["query=".len..query_end], " ");
        if (fieldNumber(line, " 1t_p50_us=")) |value_us| {
            record(table, side, .fails_job, .{ "core/", query, "/1t" }, value_us);
        }
        if (fieldNumber(line, " par_p50_us=")) |value_us| {
            record(table, side, .report_only, .{ "core/", query, "/par" }, value_us);
        }
    }
    assert(line_index <= log_line_count_max);
}

fn parseAppLog(log: []const u8, side: Side, table: *Table) void {
    const prefix = "NANOSPOT_BENCH ";
    var lines = std.mem.splitScalar(u8, log, '\n');
    var line_index: u32 = 0;
    while (line_index < log_line_count_max) : (line_index += 1) {
        const line = lines.next() orelse break;
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const metric = fieldText(line, " metric=") orelse continue;
        const gate = appGate(metric);
        if (fieldNumber(line, " p50_us=")) |value_us| {
            record(table, side, gate, .{ "app/", metric, "" }, value_us);
        }
        if (fieldNumber(line, " m_p50_us=")) |value_us| {
            record(table, side, gate, .{ "app/", metric, "/m" }, value_us);
        }
    }
    assert(line_index <= log_line_count_max);
}

// The first frame with icons waits on the icon worker thread, so like `/par`
// it varies with runner thread scheduling: one CI run measured +27% with no
// app change.
fn appGate(metric: []const u8) Gate {
    assert(metric.len > 0);
    return if (std.mem.eql(u8, metric, "first_frame_with_icons")) .report_only else .fails_job;
}

fn fieldText(line: []const u8, key: []const u8) ?[]const u8 {
    assert(key.len > 1);
    assert(key[0] == ' ');
    const key_index = std.mem.indexOf(u8, line, key) orelse return null;
    const rest = std.mem.trimStart(u8, line[key_index + key.len ..], " ");
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

fn fieldNumber(line: []const u8, key: []const u8) ?f64 {
    const text = fieldText(line, key) orelse return null;
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (value < 0) return null;
    return value;
}

fn record(table: *Table, side: Side, gate: Gate, parts: [3][]const u8, value_us: f64) void {
    assert(value_us >= 0);
    assert(table.count <= metric_count_max);
    var name_buf: [metric_name_size_max]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{s}{s}{s}", .{ parts[0], parts[1], parts[2] }) catch
        return;
    const metric = findOrAdd(table, name, gate) orelse return;
    assert(metric.gate == gate);
    switch (side) {
        .base => metric.base_min_us = @min(metric.base_min_us, value_us),
        .head => metric.head_min_us = @min(metric.head_min_us, value_us),
    }
}

fn findOrAdd(table: *Table, name: []const u8, gate: Gate) ?*Metric {
    assert(name.len > 0);
    assert(name.len <= metric_name_size_max);
    for (table.metrics[0..table.count]) |*metric| {
        if (std.mem.eql(u8, metric.name(), name)) return metric;
    }
    if (table.count == metric_count_max) return null;
    const metric = &table.metrics[table.count];
    metric.* = .{ .name_len = @intCast(name.len), .gate = gate };
    @memcpy(metric.name_buf[0..name.len], name);
    table.count += 1;
    assert(table.count <= metric_count_max);
    return metric;
}

fn report(out: *std.Io.Writer, table: *const Table, options: *const Options) !u32 {
    assert(table.count <= metric_count_max);
    try out.print(
        "### Bench regression\n\nMinimum p50 over {d} rounds per tree. A metric regresses " ++
            "when head exceeds base by more than {d:.0}% and {d:.1} us. Parallel search " ++
            "(`/par`) and `app/first_frame_with_icons` vary with runner thread scheduling, " ++
            "so they report without failing the job.\n\n",
        .{ options.rounds, options.tolerance_pct, options.floor_us },
    );
    try out.writeAll("| metric | base p50 us | head p50 us | change | status |\n");
    try out.writeAll("|---|---:|---:|---:|---|\n");
    var regressions: u32 = 0;
    var regressions_report_only: u32 = 0;
    for (table.metrics[0..table.count]) |*metric| {
        const status = classify(metric, options);
        if (status == .regressed) {
            switch (metric.gate) {
                .fails_job => regressions += 1,
                .report_only => regressions_report_only += 1,
            }
        }
        try writeRow(out, metric, status);
    }
    try out.print("\n{d} regressed of {d} metrics, plus {d} report-only.\n", .{
        regressions, table.count, regressions_report_only,
    });
    assert(regressions <= table.count);
    return regressions;
}

fn classify(metric: *const Metric, options: *const Options) Status {
    assert(options.tolerance_pct >= 0);
    assert(options.floor_us >= 0);
    if (!std.math.isFinite(metric.head_min_us)) return .removed;
    if (!std.math.isFinite(metric.base_min_us)) return .added;
    const ratio = options.tolerance_pct / 100;
    const limit_us = @max(metric.base_min_us * (1 + ratio), metric.base_min_us + options.floor_us);
    if (metric.head_min_us > limit_us) return .regressed;
    if (metric.head_min_us < metric.base_min_us * (1 - ratio)) return .improved;
    return .ok;
}

fn writeRow(out: *std.Io.Writer, metric: *const Metric, status: Status) !void {
    assert(metric.name_len > 0);
    const name = metric.name();
    switch (status) {
        .removed => try out.print("| {s} | {d:.2} | - | - | removed |\n", .{ name, metric.base_min_us }),
        .added => try out.print("| {s} | - | {d:.2} | - | added |\n", .{ name, metric.head_min_us }),
        .ok, .regressed, .improved => {
            const change_pct = if (metric.base_min_us > 0)
                (metric.head_min_us - metric.base_min_us) / metric.base_min_us * 100
            else
                0;
            const label = switch (status) {
                .regressed => switch (metric.gate) {
                    .fails_job => "**regressed**",
                    .report_only => "regressed (report-only)",
                },
                .improved => "improved",
                else => "ok",
            };
            try out.print("| {s} | {d:.2} | {d:.2} | {d:.1}% | {s} |\n", .{
                name, metric.base_min_us, metric.head_min_us, change_pct, label,
            });
        },
    }
}

fn runLogged(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    env: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) ![]const u8 {
    assert(cwd.len > 0);
    assert(argv.len > 0);
    const res = try std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .expand_arg0 = .expand,
    });
    if (!res.term.success()) {
        std.debug.print("bench-regression: {s} failed in {s}:\n{s}{s}", .{
            argv[0], cwd, res.stdout, res.stderr,
        });
        return error.StepFailed;
    }
    return std.mem.concat(arena, u8, &.{ res.stdout, res.stderr });
}
