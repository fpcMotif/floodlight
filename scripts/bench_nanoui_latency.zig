const std = @import("std");
const assert = std.debug.assert;

/// Which line a metric's gate reads: frame metrics end at the display
/// (`NANOSPOT_DISPLAY at_display_p99_us`), actions at the hand-off
/// (`NANOSPOT_LATENCY p99_us`). Budgets match `Budgets` in app/src/latency_probe.zig.
const GateSource = enum { display, latency };

const MetricSpec = struct {
    name: []const u8,
    budget_us: u64,
    source: GateSource,
};

const required_metrics = [_]MetricSpec{
    .{ .name = "summon", .budget_us = 85_000, .source = .display },
    .{ .name = "keystroke_new_rows", .budget_us = 75_000, .source = .display },
    .{ .name = "keystroke_same_rows", .budget_us = 90_000, .source = .display },
    .{ .name = "switch_to_board", .budget_us = 95_000, .source = .display },
    .{ .name = "return_to_hidden", .budget_us = 34_000, .source = .latency },
    .{ .name = "reveal_to_hidden", .budget_us = 12_500, .source = .latency },
};

const SessionStats = struct {
    seen: [required_metrics.len]bool = @splat(false),
    runs: [required_metrics.len]u64 = @splat(0),
    p99_us: [required_metrics.len]u64 = @splat(0),
    done_seen: bool = false,
    timeouts: ?u64 = null,
    switch_decodes: ?u64 = null,
};

const SessionConfig = struct {
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    scratch_root: []const u8,
    template_home: []const u8,
    bin_path: []const u8,
    retention: []const u8,
    extra_args: []const [:0]const u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const zig_bin = if (args.len >= 2) args[1] else "zig";
    const extra_args = if (args.len > 2) args[2..] else &.{};
    assert(zig_bin.len > 0);

    const root = try std.process.currentPathAlloc(init.io, arena);
    assert(root.len > 0);
    const core_dir = try std.fs.path.join(arena, &.{ root, "core" });
    const app_dir = try std.fs.path.join(arena, &.{ root, "app" });
    const core_prefix = try std.fs.path.join(arena, &.{ root, ".build/core" });

    try runStep(init.io, core_dir, null, &.{ zig_bin, "build", "--release", "--prefix", core_prefix });
    try runStep(init.io, app_dir, null, &.{ zig_bin, "build", "bundle", "--release" });

    const tmp = std.mem.trimEnd(u8, init.environ_map.get("TMPDIR") orelse "/tmp", "/");
    const scratch_root = try std.fmt.allocPrint(
        arena,
        "{s}/nanospot-latency-{d}",
        .{ tmp, std.c.getpid() },
    );
    std.Io.Dir.cwd().deleteTree(init.io, scratch_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(init.io, scratch_root) catch {};

    const nscore = try std.fs.path.join(arena, &.{ core_prefix, "bin/nscore" });
    const bin_path = try std.fs.path.join(
        arena,
        &.{ app_dir, "zig-out/Nanospot.app/Contents/MacOS/nanospot" },
    );
    const entries = init.environ_map.get("NANOSPOT_LATENCY_ENTRIES") orelse "750000";
    const template_home = try seedTemplateHome(
        gpa,
        init.io,
        init.environ_map,
        scratch_root,
        nscore,
        bin_path,
        entries,
    );

    const retentions = init.environ_map.get("NANOSPOT_RETENTION_SECONDS") orelse "0 300";
    var overall_ok = true;
    var it = std.mem.tokenizeAny(u8, retentions, " \t\r\n");
    var count: u32 = 0;
    while (count < 16) : (count += 1) {
        const ret = it.next() orelse break;
        const ok = try runRetentionSession(gpa, &.{
            .io = init.io,
            .base_env = init.environ_map,
            .scratch_root = scratch_root,
            .template_home = template_home,
            .bin_path = bin_path,
            .retention = ret,
            .extra_args = extra_args,
        });
        if (!ok) overall_ok = false;
    }
    if (!overall_ok) std.process.exit(1);
}

fn seedTemplateHome(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    scratch_root: []const u8,
    nscore: []const u8,
    bin_path: []const u8,
    entries: []const u8,
) ![]u8 {
    assert(scratch_root.len > 0);
    assert(entries.len > 0);
    const template_home = try std.fs.path.join(gpa, &.{ scratch_root, "template" });
    const apps_dir = try std.fs.path.join(gpa, &.{ template_home, "Applications" });
    defer gpa.free(apps_dir);
    const support_dir = try std.fs.path.join(
        gpa,
        &.{ template_home, "Library/Application Support/Nanospot" },
    );
    defer gpa.free(support_dir);
    try std.Io.Dir.cwd().createDirPath(io, apps_dir);
    try std.Io.Dir.cwd().createDirPath(io, support_dir);

    const flix_path = try std.fs.path.join(gpa, &.{ support_dir, "names.flix" });
    defer gpa.free(flix_path);
    const synth_res = try std.process.run(gpa, io, .{
        .argv = &.{ nscore, "synth", flix_path, entries },
        .expand_arg0 = .expand,
    });
    defer gpa.free(synth_res.stdout);
    defer gpa.free(synth_res.stderr);
    if (!synth_res.term.eql(.success)) return error.SynthFailed;

    var env = try base_env.clone(gpa);
    defer env.deinit();
    try env.put("HOME", template_home);
    const seed_res = try std.process.run(gpa, io, .{
        .argv = &.{ bin_path, "--nanospot-memory-seed" },
        .environ_map = &env,
        .expand_arg0 = .expand,
    });
    defer gpa.free(seed_res.stdout);
    defer gpa.free(seed_res.stderr);
    if (!seed_res.term.eql(.success)) return error.SeedFailed;
    return template_home;
}

fn runRetentionSession(gpa: std.mem.Allocator, cfg: *const SessionConfig) !bool {
    assert(cfg.retention.len > 0);
    assert(cfg.bin_path.len > 0);
    const scratch_home = try std.fmt.allocPrint(
        gpa,
        "{s}/home-{s}",
        .{ cfg.scratch_root, cfg.retention },
    );
    defer gpa.free(scratch_home);
    defer std.Io.Dir.cwd().deleteTree(cfg.io, scratch_home) catch {};

    try runStep(cfg.io, cfg.scratch_root, null, &.{
        "/usr/bin/ditto",
        cfg.template_home,
        scratch_home,
    });

    var out_buf: [4096]u8 = undefined;
    // Streaming: each session opens its own writer, and a positional one
    // starts at offset 0, so a redirected file kept only the last session.
    var stdout_writer = std.Io.File.stdout().writerStreaming(cfg.io, &out_buf);
    const out = &stdout_writer.interface;
    try out.print("NANOSPOT_LATENCY retention_seconds={s}\n", .{cfg.retention});
    try out.flush();

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, cfg.bin_path);
    try argv.append(gpa, "--nanospot-latency-session");
    for (cfg.extra_args) |extra| try argv.append(gpa, extra);
    try argv.append(gpa, "-sessionRetentionSeconds");
    try argv.append(gpa, cfg.retention);

    var env = try cfg.base_env.clone(gpa);
    defer env.deinit();
    try env.put("HOME", scratch_home);

    const res = try std.process.run(gpa, cfg.io, .{
        .argv = argv.items,
        .environ_map = &env,
        .expand_arg0 = .expand,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const combined = try std.mem.concat(gpa, u8, &.{ res.stdout, res.stderr });
    defer gpa.free(combined);

    const stats = try parseAndEchoSession(out, combined);
    try out.flush();
    if (!stats.done_seen) {
        std.debug.print(
            "bench-nanoui-latency: session (retention={s}s) did not finish:\n{s}",
            .{ cfg.retention, combined },
        );
        return false;
    }
    return evaluateBudgets(out, cfg.retention, &stats);
}

fn parseAndEchoSession(out: *std.Io.Writer, log: []const u8) !SessionStats {
    var stats: SessionStats = .{};
    var lines = std.mem.splitScalar(u8, log, '\n');
    const max_lines: u32 = 16_384;
    var count: u32 = 0;
    while (count < max_lines) : (count += 1) {
        const raw = lines.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "NANOSPOT_LATENCY ") or
            std.mem.startsWith(u8, line, "NANOSPOT_DISPLAY "))
        {
            try out.print("{s}\n", .{line});
        }
        if (std.mem.startsWith(u8, line, "NANOSPOT_LATENCY ")) {
            parseMetricLine(line["NANOSPOT_LATENCY ".len..], .latency, &stats);
        } else if (std.mem.startsWith(u8, line, "NANOSPOT_DISPLAY ")) {
            parseMetricLine(line["NANOSPOT_DISPLAY ".len..], .display, &stats);
        }
    }
    assert(count <= max_lines);
    return stats;
}

fn parseMetricLine(rest: []const u8, source: GateSource, stats: *SessionStats) void {
    const runs_key = if (source == .display) "at_display_runs" else "runs";
    const p99_key = if (source == .display) "at_display_p99_us" else "p99_us";
    var metric_name: ?[]const u8 = null;
    var runs_val: u64 = 0;
    var p99_val: u64 = 0;
    var is_done = false;
    var tok_it = std.mem.tokenizeScalar(u8, rest, ' ');
    var idx: u32 = 0;
    while (idx < 64) : (idx += 1) {
        const tok = tok_it.next() orelse break;
        if (idx == 0 and std.mem.eql(u8, tok, "done")) {
            is_done = true;
            stats.done_seen = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, tok, '=') orelse continue;
        const k = tok[0..eq];
        const v = tok[eq + 1 ..];
        if (std.mem.eql(u8, k, "metric")) metric_name = v;
        if (std.mem.eql(u8, k, runs_key)) runs_val = std.fmt.parseInt(u64, v, 10) catch 0;
        if (std.mem.eql(u8, k, p99_key)) p99_val = std.fmt.parseInt(u64, v, 10) catch 0;
        if (is_done and std.mem.eql(u8, k, "timeouts")) {
            stats.timeouts = std.fmt.parseInt(u64, v, 10) catch null;
        }
        if (is_done and std.mem.eql(u8, k, "switch_decodes")) {
            stats.switch_decodes = std.fmt.parseInt(u64, v, 10) catch null;
        }
    }
    assert(idx <= 64);
    const name = metric_name orelse return;
    for (required_metrics, 0..) |spec, i| {
        if (spec.source == source and std.mem.eql(u8, spec.name, name)) {
            stats.seen[i] = true;
            stats.runs[i] = runs_val;
            stats.p99_us[i] = p99_val;
            return;
        }
    }
}

fn evaluateBudgets(
    out: *std.Io.Writer,
    retention: []const u8,
    stats: *const SessionStats,
) !bool {
    assert(retention.len > 0);
    assert(stats.done_seen);
    var ok = true;
    for (required_metrics, 0..) |spec, i| {
        if (!stats.seen[i]) {
            std.debug.print(
                "bench-nanoui-latency (retention={s}s): missing metric {s}\n",
                .{ retention, spec.name },
            );
            ok = false;
        } else if (stats.runs[i] == 0) {
            std.debug.print(
                "bench-nanoui-latency (retention={s}s): {s} has 0 runs (budget {d} us)\n",
                .{ retention, spec.name, spec.budget_us },
            );
            ok = false;
        } else if (stats.p99_us[i] > spec.budget_us) {
            std.debug.print(
                "bench-nanoui-latency (retention={s}s): {s} p99 {d} us exceeds the {d} us budget\n",
                .{ retention, spec.name, stats.p99_us[i], spec.budget_us },
            );
            ok = false;
        } else {
            try out.print(
                "bench-nanoui-latency (retention={s}s): {s} p99 {d} us within the {d} us budget\n",
                .{ retention, spec.name, stats.p99_us[i], spec.budget_us },
            );
        }
    }
    if (stats.timeouts == null or stats.timeouts.? > 0) {
        std.debug.print(
            "bench-nanoui-latency (retention={s}s): timeouts={d} exceeds 0\n",
            .{ retention, stats.timeouts orelse 999 },
        );
        ok = false;
    }
    if (stats.switch_decodes == null or stats.switch_decodes.? > 0) {
        std.debug.print(
            "bench-nanoui-latency (retention={s}s): switch_decodes={d} exceeds 0\n",
            .{ retention, stats.switch_decodes orelse 999 },
        );
        ok = false;
    }
    try out.flush();
    return ok;
}

fn runStep(
    io: std.Io,
    cwd: []const u8,
    env: ?*const std.process.Environ.Map,
    argv: []const []const u8,
) !void {
    assert(cwd.len > 0);
    assert(argv.len > 0);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .expand_arg0 = .expand,
    });
    errdefer child.kill(io);
    const term = try child.wait(io);
    if (!term.eql(.success)) std.process.exit(1);
}
