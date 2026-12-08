const std = @import("std");
const assert = std.debug.assert;

const cycles: u32 = 3;
const expiry_wait_ms: u64 = 4000;
const poll_interval_ms: u64 = 200;
const max_poll_ticks: u32 = 900;

const Sample = struct {
    footprint_mb: f64,
    peak_mb: f64,
};

const CategoryEntry = struct {
    name: []const u8,
    mb: f64,
};

const RunningSession = struct {
    scratch_home: []u8,
    log_path: []u8,
    report_path: []u8,
    child: std.process.Child,
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const zig_bin = if (args.len >= 2) args[1] else "zig";
    assert(zig_bin.len > 0);

    const idle_budget_mb = parseEnvFloat(init.environ_map, "NANOSPOT_IDLE_BUDGET_MB", 44.0);
    const peak_budget_mb = parseEnvFloat(init.environ_map, "NANOSPOT_PEAK_BUDGET_MB", 67.0);
    assert(idle_budget_mb > 0);
    assert(peak_budget_mb > 0);

    const root = try std.process.currentPathAlloc(init.io, arena);
    const app_dir = try std.fs.path.join(arena, &.{ root, "app" });
    try runBuildBundle(init.io, app_dir, zig_bin);

    const bin_path = try std.fs.path.join(
        arena,
        &.{ app_dir, "zig-out/Nanospot.app/Contents/MacOS/nanospot" },
    );

    var out_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout_writer.interface;

    var max_peak_mb: f64 = 0;
    var status_ok = true;

    var s0 = try startSession(gpa, init.io, init.environ_map, bin_path, "0");
    const idle_mb = monitorUntilFinalIdle(gpa, init.io, out, &s0, &max_peak_mb) catch |err| {
        stopSession(gpa, init.io, &s0);
        return err;
    };
    stopSession(gpa, init.io, &s0);
    if (!try checkBudget(out, "idle", idle_mb, idle_budget_mb)) status_ok = false;

    var s2 = try startSession(gpa, init.io, init.environ_map, bin_path, "2");
    _ = monitorUntilFinalIdle(gpa, init.io, out, &s2, &max_peak_mb) catch |err| {
        stopSession(gpa, init.io, &s2);
        return err;
    };
    sleepMs(expiry_wait_ms);
    const s2_pid = s2.child.id.?;
    const exp_sample = sampleFootprint(gpa, init.io, out, s2.report_path, s2_pid) catch |err| {
        stopSession(gpa, init.io, &s2);
        return err;
    };
    max_peak_mb = @max(max_peak_mb, exp_sample.peak_mb);
    try out.print(
        "NANOSPOT_MEMORY phase=expired footprint_mb={d:.1} peak_mb={d:.1}\n",
        .{ exp_sample.footprint_mb, exp_sample.peak_mb },
    );
    try printLargestCategories(gpa, init.io, out, s2.report_path);
    try out.flush();
    stopSession(gpa, init.io, &s2);

    if (!try checkBudget(out, "expired", exp_sample.footprint_mb, idle_budget_mb)) {
        status_ok = false;
    }
    try out.print(
        "NANOSPOT_MEMORY phase=peak footprint_mb={d:.1} budget_mb={d:.1}\n",
        .{ max_peak_mb, peak_budget_mb },
    );
    if (!try checkBudget(out, "peak", max_peak_mb, peak_budget_mb)) status_ok = false;
    try out.flush();
    if (!status_ok) std.process.exit(1);
}

fn parseEnvFloat(
    env: *const std.process.Environ.Map,
    key: []const u8,
    default_val: f64,
) f64 {
    assert(key.len > 0);
    assert(default_val > 0);
    const raw = env.get(key) orelse return default_val;
    const v = std.fmt.parseFloat(f64, raw) catch return default_val;
    return if (std.math.isFinite(v) and v > 0) v else default_val;
}

fn runBuildBundle(io: std.Io, app_dir: []const u8, zig_bin: []const u8) !void {
    assert(app_dir.len > 0);
    assert(zig_bin.len > 0);
    var child = try std.process.spawn(io, .{
        .argv = &.{ zig_bin, "build", "bundle", "--release" },
        .cwd = .{ .path = app_dir },
        .expand_arg0 = .expand,
    });
    errdefer child.kill(io);
    const term = try child.wait(io);
    if (!term.eql(.success)) std.process.exit(1);
}

fn startSession(
    gpa: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    bin_path: []const u8,
    retention_s: []const u8,
) !RunningSession {
    assert(bin_path.len > 0);
    assert(retention_s.len > 0);
    const tmp = std.mem.trimEnd(u8, base_env.get("TMPDIR") orelse "/tmp", "/");
    const scratch_home = try std.fmt.allocPrint(
        gpa,
        "{s}/nanospot-memory-{d}-{s}",
        .{ tmp, std.c.getpid(), retention_s },
    );
    errdefer gpa.free(scratch_home);
    std.Io.Dir.cwd().deleteTree(io, scratch_home) catch {};
    const apps_dir = try std.fs.path.join(gpa, &.{ scratch_home, "Applications" });
    defer gpa.free(apps_dir);
    try std.Io.Dir.cwd().createDirPath(io, apps_dir);

    const log_path = try std.fs.path.join(gpa, &.{ scratch_home, "session.log" });
    errdefer gpa.free(log_path);
    const report_path = try std.fs.path.join(gpa, &.{ scratch_home, "footprint.json" });
    errdefer gpa.free(report_path);

    var env = try base_env.clone(gpa);
    defer env.deinit();
    try env.put("HOME", scratch_home);

    const seed_res = try std.process.run(gpa, io, .{
        .argv = &.{ bin_path, "--nanospot-memory-seed" },
        .environ_map = &env,
        .expand_arg0 = .expand,
    });
    gpa.free(seed_res.stdout);
    gpa.free(seed_res.stderr);
    if (!seed_res.term.eql(.success)) return error.SeedFailed;

    var log_file = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = true });
    defer log_file.close(io);

    const child = try std.process.spawn(io, .{
        .argv = &.{
            bin_path,
            "--nanospot-memory-session",
            "-sessionRetentionSeconds",
            retention_s,
        },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
        .expand_arg0 = .expand,
    });
    return .{
        .scratch_home = scratch_home,
        .log_path = log_path,
        .report_path = report_path,
        .child = child,
    };
}

fn stopSession(gpa: std.mem.Allocator, io: std.Io, s: *RunningSession) void {
    assert(s.scratch_home.len > 0);
    assert(s.log_path.len > 0);
    s.child.kill(io);
    std.Io.Dir.cwd().deleteTree(io, s.scratch_home) catch {};
    gpa.free(s.report_path);
    gpa.free(s.log_path);
    gpa.free(s.scratch_home);
}

fn monitorUntilFinalIdle(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    s: *RunningSession,
    max_peak_mb: *f64,
) !f64 {
    const pid = s.child.id orelse return error.AppExitedEarly;
    assert(pid > 0);
    var seen_markers: usize = 0;
    var tick: u32 = 0;
    while (tick < max_poll_ticks) : (tick += 1) {
        if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) {
            const log_bytes = std.Io.Dir.cwd().readFileAlloc(
                io,
                s.log_path,
                gpa,
                .limited(1024 * 1024),
            ) catch "";
            defer if (log_bytes.len > 0) gpa.free(log_bytes);
            std.debug.print("bench-nanoui-memory: the app exited early:\n{s}", .{log_bytes});
            std.process.exit(1);
        }
        const log_bytes = try std.Io.Dir.cwd().readFileAlloc(
            io,
            s.log_path,
            gpa,
            .limited(4 * 1024 * 1024),
        );
        defer gpa.free(log_bytes);

        if (try processNewMarkers(gpa, io, out, s, log_bytes, &seen_markers, max_peak_mb)) |idle| {
            return idle;
        }
        sleepMs(poll_interval_ms);
    }
    std.debug.print("bench-nanoui-memory: no final idle marker within 180 s\n", .{});
    std.process.exit(1);
}

fn processNewMarkers(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    s: *RunningSession,
    log_bytes: []const u8,
    seen_markers: *usize,
    max_peak_mb: *f64,
) !?f64 {
    const pid = s.child.id.?;
    assert(pid > 0);
    var markers: [32][]const u8 = undefined;
    var marker_count: usize = 0;
    var catalog_line: ?[]const u8 = null;
    var last_thumbs_line: ?[]const u8 = null;

    var it = std.mem.splitScalar(u8, log_bytes, '\n');
    var line_idx: u32 = 0;
    while (line_idx < 8192) : (line_idx += 1) {
        const raw = it.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (catalog_line == null and std.mem.startsWith(u8, line, "NANOSPOT_CATALOG ")) {
            catalog_line = line;
        } else if (std.mem.startsWith(u8, line, "NANOSPOT_MEMORY_THUMBS ")) {
            last_thumbs_line = line;
        } else if (std.mem.startsWith(u8, line, "NANOSPOT_MEMORY ") and
            marker_count < markers.len)
        {
            markers[marker_count] = std.mem.trim(u8, line["NANOSPOT_MEMORY ".len..], " ");
            marker_count += 1;
        }
    }
    assert(marker_count <= markers.len);

    const target_marker = std.fmt.comptimePrint("phase=idle cycle={d}", .{cycles});
    while (seen_markers.* < marker_count) {
        const idx = seen_markers.*;
        seen_markers.* += 1;
        if (idx == 0) {
            if (catalog_line) |cl| try out.print("{s}\n", .{cl});
        }
        const marker = markers[idx];
        const sample = try sampleFootprint(gpa, io, out, s.report_path, pid);
        max_peak_mb.* = @max(max_peak_mb.*, sample.peak_mb);
        try out.print(
            "NANOSPOT_MEMORY {s} footprint_mb={d:.1} peak_mb={d:.1}\n",
            .{ marker, sample.footprint_mb, sample.peak_mb },
        );
        try printLargestCategories(gpa, io, out, s.report_path);
        try out.flush();
        if (std.mem.eql(u8, marker, target_marker)) {
            if (last_thumbs_line) |tl| {
                try out.print("{s}\n", .{tl});
                try out.flush();
            }
            return sample.footprint_mb;
        }
    }
    return null;
}

fn sampleFootprint(
    gpa: std.mem.Allocator,
    io: std.Io,
    _: *std.Io.Writer,
    report_path: []const u8,
    pid: std.posix.pid_t,
) !Sample {
    assert(report_path.len > 0);
    assert(pid > 0);
    var pid_buf: [24]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/footprint", "-f", "bytes", "-j", report_path, pid_str },
        .expand_arg0 = .expand,
    });
    gpa.free(res.stdout);
    gpa.free(res.stderr);

    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        report_path,
        gpa,
        .limited(16 * 1024 * 1024),
    );
    defer gpa.free(json_bytes);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), json_bytes, .{});
    const proc0 = parsed.value.object.get("processes").?.array.items[0].object;
    const fp_bytes = jsonFloat(proc0.get("footprint"));
    const aux = proc0.get("auxiliary").?.object;
    const peak_bytes = jsonFloat(aux.get("phys_footprint_peak"));
    return .{
        .footprint_mb = roundTenths(fp_bytes / 1048576.0),
        .peak_mb = roundTenths(peak_bytes / 1048576.0),
    };
}

fn printLargestCategories(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    report_path: []const u8,
) !void {
    assert(report_path.len > 0);
    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        report_path,
        gpa,
        .limited(16 * 1024 * 1024),
    );
    defer gpa.free(json_bytes);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json_bytes, .{});
    const proc0 = parsed.value.object.get("processes").?.array.items[0].object;
    const cats = proc0.get("categories").?.object;

    var list: std.ArrayList(CategoryEntry) = .empty;
    var it = cats.iterator();
    var count: u32 = 0;
    while (count < 512) : (count += 1) {
        const kv = it.next() orelse break;
        const obj = kv.value_ptr.object;
        const dirty = jsonFloat(obj.get("dirty"));
        const swapped = jsonFloat(obj.get("swapped"));
        try list.append(a, .{
            .name = kv.key_ptr.*,
            .mb = roundTenths((dirty + swapped) / 1048576.0),
        });
    }
    assert(count <= 512);
    std.sort.pdq(CategoryEntry, list.items, {}, categoryDesc);
    const limit = @min(list.items.len, 6);
    assert(limit <= 6);
    for (list.items[0..limit]) |cat| {
        try out.print("    {s}: {d:.1} MB\n", .{ cat.name, cat.mb });
    }
}

fn categoryDesc(_: void, a: CategoryEntry, b: CategoryEntry) bool {
    return a.mb > b.mb;
}

fn jsonFloat(val: ?std.json.Value) f64 {
    const v = val orelse return 0;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => 0,
    };
}

fn roundTenths(v: f64) f64 {
    assert(std.math.isFinite(v));
    return @round(v * 10.0) / 10.0;
}

fn checkBudget(out: *std.Io.Writer, label: []const u8, mb: f64, budget_mb: f64) !bool {
    assert(label.len > 0);
    assert(budget_mb > 0);
    if (mb > budget_mb) {
        std.debug.print(
            "bench-nanoui-memory: {s} footprint {d:.1} MB exceeds the {d:.0} MB budget\n",
            .{ label, mb, budget_mb },
        );
        return false;
    }
    try out.print(
        "bench-nanoui-memory: {s} footprint {d:.1} MB within the {d:.0} MB budget\n",
        .{ label, mb, budget_mb },
    );
    return true;
}

fn sleepMs(ms: u64) void {
    assert(ms > 0);
    assert(ms <= 60_000);
    var ts: std.c.timespec = .{
        .sec = @intCast(@divFloor(ms, 1000)),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&ts, null);
}
