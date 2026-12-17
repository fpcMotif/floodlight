const std = @import("std");
const assert = std.debug.assert;

const lsregister_bin =
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/" ++
    "LaunchServices.framework/Support/lsregister";

const Options = struct {
    zig_bin: []const u8 = "zig",
    dest: []const u8 = "/Applications/Nanospot.app",
    sign_identity: ?[]const u8 = null,
    prune_stale: bool = false,
    require_index: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const raw_args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(raw_args, init.environ_map);
    if (opts.dest.len == 0 or std.mem.eql(u8, opts.dest, "/")) {
        std.debug.print("install-app: refusing unsafe destination: '{s}'\n", .{opts.dest});
        std.process.exit(2);
    }
    assert(opts.zig_bin.len > 0);
    assert(opts.dest.len > 1);

    const root = try std.process.currentPathAlloc(init.io, arena);
    const app_dir = try std.fs.path.join(arena, &.{ root, "app" });
    const src_bundle = try std.fs.path.join(arena, &.{ app_dir, "zig-out/Nanospot.app" });

    std.Io.Dir.cwd().deleteTree(init.io, src_bundle) catch {};
    if (opts.sign_identity) |identity| {
        const sign_arg = try std.fmt.allocPrint(arena, "-Dsign-identity={s}", .{identity});
        try runStep(init.io, app_dir, &.{ opts.zig_bin, "build", "bundle", "--release", sign_arg });
    } else {
        try runStep(init.io, app_dir, &.{ opts.zig_bin, "build", "bundle", "--release" });
    }
    if (!pathExists(src_bundle)) {
        std.debug.print("install-app: built bundle missing at {s}\n", .{src_bundle});
        std.process.exit(1);
    }

    var out_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const out = &stdout_writer.interface;

    try quitRunning(gpa, init.io, opts.dest);
    try replaceBundleViaTrash(init.io, src_bundle, opts.dest);
    try verifyInstalledBundle(gpa, init.io, out, opts.dest);
    try auditLaunchServices(gpa, init.io, out, opts.prune_stale);
    try checkFileIndex(init.io, out, init.environ_map, opts.require_index);
    try out.flush();
}

fn parseArgs(args: []const [:0]const u8, env: *const std.process.Environ.Map) Options {
    const env_sign_identity = env.get("NANOSPOT_SIGN_IDENTITY");
    var opts: Options = .{
        .dest = env.get("NANOSPOT_INSTALL_DEST") orelse "/Applications/Nanospot.app",
        .sign_identity = if (env_sign_identity) |id| if (id.len > 0) id else null else null,
        .require_index = std.mem.eql(u8, env.get("NANOSPOT_REQUIRE_FILE_INDEX") orelse "0", "1"),
    };
    var i: usize = 1;
    if (i < args.len and !std.mem.startsWith(u8, args[i], "-")) {
        opts.zig_bin = args[i];
        i += 1;
    }
    assert(i <= args.len);
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--dest")) {
            if (i + 1 >= args.len) {
                std.debug.print("install-app: --dest requires an argument\n", .{});
                std.process.exit(2);
            }
            i += 1;
            opts.dest = args[i];
        } else if (std.mem.startsWith(u8, arg, "--dest=")) {
            opts.dest = arg["--dest=".len..];
        } else if (std.mem.eql(u8, arg, "--sign-identity")) {
            if (i + 1 >= args.len) {
                std.debug.print("install-app: --sign-identity requires an argument\n", .{});
                std.process.exit(2);
            }
            i += 1;
            const id: []const u8 = args[i];
            if (id.len == 0) {
                std.debug.print("install-app: --sign-identity must not be empty\n", .{});
                std.process.exit(2);
            }
            opts.sign_identity = id;
        } else if (std.mem.startsWith(u8, arg, "--sign-identity=")) {
            const id = arg["--sign-identity=".len..];
            if (id.len == 0) {
                std.debug.print("install-app: --sign-identity must not be empty\n", .{});
                std.process.exit(2);
            }
            opts.sign_identity = id;
        } else if (std.mem.eql(u8, arg, "--prune-stale")) {
            opts.prune_stale = true;
        } else if (std.mem.eql(u8, arg, "--require-index")) {
            opts.require_index = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            std.process.exit(0);
        } else {
            std.debug.print("install-app: unknown option: {s}\n", .{arg});
            printUsage();
            std.process.exit(2);
        }
    }
    assert(opts.zig_bin.len > 0);
    return opts;
}

fn printUsage() void {
    std.debug.print(
        "usage: install-app [--dest PATH] [--sign-identity ID] [--prune-stale] [--require-index]\n" ++
            "  --dest PATH         Install destination (default: /Applications/Nanospot.app)\n" ++
            "  --sign-identity ID  codesign identity (or set NANOSPOT_SIGN_IDENTITY)\n" ++
            "  --prune-stale       Unregister stale LaunchServices records for deleted builds\n" ++
            "  --require-index     Exit non-zero if names.flix is missing\n",
        .{},
    );
}

fn quitRunning(gpa: std.mem.Allocator, io: std.Io, dest: []const u8) !void {
    assert(dest.len > 0);
    const pattern = try std.fmt.allocPrint(gpa, "{s}/Contents/MacOS/nanospot", .{dest});
    defer gpa.free(pattern);
    if (!try isProcessMatching(gpa, io, pattern)) return;

    if (std.mem.eql(u8, dest, "/Applications/Nanospot.app")) {
        const quit_cmd = "tell application id \"com.nanospot.app\" to quit";
        if (std.process.run(gpa, io, .{
            .argv = &.{ "/usr/bin/osascript", "-e", quit_cmd },
            .expand_arg0 = .expand,
        })) |res| {
            gpa.free(res.stdout);
            gpa.free(res.stderr);
        } else |_| {}
        if (try waitExit(gpa, io, pattern, 30)) return;
    }
    if (std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/pkill", "-f", pattern },
        .expand_arg0 = .expand,
    })) |res| {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    } else |_| {}
    if (try waitExit(gpa, io, pattern, 20)) return;
    std.debug.print("install-app: process at {s} did not quit\n", .{dest});
    std.process.exit(1);
}

fn isProcessMatching(gpa: std.mem.Allocator, io: std.Io, pattern: []const u8) !bool {
    assert(pattern.len > 0);
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/pgrep", "-f", pattern },
        .expand_arg0 = .expand,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return res.term.success();
}

fn waitExit(gpa: std.mem.Allocator, io: std.Io, pattern: []const u8, limit: u32) !bool {
    assert(limit > 0);
    assert(limit <= 100);
    var tries: u32 = 0;
    while (tries < limit) : (tries += 1) {
        if (!try isProcessMatching(gpa, io, pattern)) return true;
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, null);
    }
    return false;
}

fn replaceBundleViaTrash(io: std.Io, src_bundle: []const u8, dest: []const u8) !void {
    assert(src_bundle.len > 0);
    assert(dest.len > 0);
    if (pathExists(dest)) {
        try runStep(io, "/", &.{ "/usr/bin/trash", dest });
    }
    if (pathExists(dest)) {
        std.debug.print("install-app: refused to copy over existing bundle at {s}\n", .{dest});
        std.process.exit(1);
    }
    if (std.fs.path.dirname(dest)) |parent| {
        if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    try runStep(io, "/", &.{ "/usr/bin/ditto", src_bundle, dest });
}

fn verifyInstalledBundle(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    dest: []const u8,
) !void {
    assert(dest.len > 0);
    const macos_dir = try std.fs.path.join(gpa, &.{ dest, "Contents/MacOS" });
    defer gpa.free(macos_dir);
    try verifySingleExecutable(io, macos_dir);
    try runStep(io, "/", &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", "-vv", dest });

    const dv = try std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/codesign", "-dv", dest },
        .expand_arg0 = .expand,
    });
    defer gpa.free(dv.stdout);
    defer gpa.free(dv.stderr);
    const dv_text = try std.mem.concat(gpa, u8, &.{ dv.stdout, dv.stderr });
    defer gpa.free(dv_text);

    const req = try std.process.run(gpa, io, .{
        .argv = &.{ "/usr/bin/codesign", "-d", "-r-", dest },
        .expand_arg0 = .expand,
    });
    defer gpa.free(req.stdout);
    defer gpa.free(req.stderr);
    const req_text = try std.mem.concat(gpa, u8, &.{ req.stdout, req.stderr });
    defer gpa.free(req_text);

    if (!dv.term.success()) {
        std.debug.print("install-app: codesign -dv failed:\n{s}", .{dv_text});
        std.process.exit(1);
    }
    if (!req.term.success()) {
        std.debug.print("install-app: codesign -d -r- failed:\n{s}", .{req_text});
        std.process.exit(1);
    }

    const bundle_id = findPrefixedLine(dv_text, "Identifier=") orelse "<missing>";
    const designated = findLineStarting(req_text, "designated => ") orelse "<missing>";
    try out.print("Installed: {s}\n", .{dest});
    try out.print("Bundle identifier: {s}\n", .{bundle_id});
    try out.print("Designated requirement: {s}\n", .{designated});

    if (!std.mem.eql(u8, bundle_id, "com.nanospot.app")) {
        std.debug.print("install-app: unexpected bundle identifier: {s}\n", .{bundle_id});
        std.process.exit(1);
    }
    if (!hasCryptographicRequirement(designated)) {
        std.debug.print(
            "install-app: designated requirement must include a cryptographic anchor (cdhash, certificate leaf, or anchor):\n{s}",
            .{req_text},
        );
        std.process.exit(1);
    }
}

fn hasCryptographicRequirement(designated: []const u8) bool {
    if (!std.mem.startsWith(u8, designated, "designated => ")) return false;
    const expr = designated["designated => ".len..];
    return std.mem.indexOf(u8, expr, "cdhash") != null or
        std.mem.indexOf(u8, expr, "certificate leaf") != null or
        std.mem.indexOf(u8, expr, "anchor ") != null;
}

fn verifySingleExecutable(io: std.Io, macos_dir: []const u8) !void {
    assert(macos_dir.len > 0);
    var dir = try std.Io.Dir.openDirAbsolute(io, macos_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: u32 = 0;
    var has_nanospot = false;
    while (count < 64) {
        const ent = (try it.next(io)) orelse break;
        count += 1;
        if (std.mem.eql(u8, ent.name, "nanospot")) has_nanospot = true;
    }
    assert(count <= 64);
    if (count != 1 or !has_nanospot) {
        std.debug.print(
            "install-app: expected one executable (nanospot) in {s}, found {d}\n",
            .{ macos_dir, count },
        );
        std.process.exit(1);
    }
}

fn auditLaunchServices(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    prune_stale: bool,
) !void {
    if (!pathExists(lsregister_bin)) return;
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ lsregister_bin, "-dump" },
        .expand_arg0 = .expand,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    var stale_found = false;
    const sep = "----------------------------------------" ++
        "----------------------------------------\n";
    var blocks = std.mem.splitSequence(u8, res.stdout, sep);
    var b_count: u32 = 0;
    while (b_count < 65_536) : (b_count += 1) {
        const block = blocks.next() orelse break;
        const rec = parseLsBlock(block) orelse continue;
        if (seen.contains(rec.path)) continue;
        try seen.put(gpa, rec.path, {});
        if (!pathExists(rec.path)) {
            if (!stale_found) try out.writeAll("Stale LaunchServices records:\n");
            stale_found = true;
            try out.print(
                "  {s} (identifier={s})\n",
                .{ rec.path, if (rec.ident.len > 0) rec.ident else "unknown" },
            );
            if (prune_stale) {
                try runStep(io, "/", &.{ lsregister_bin, "-u", rec.path });
                try out.print("    removed with: {s} -u \"{s}\"\n", .{ lsregister_bin, rec.path });
            } else {
                try out.print("    remove: {s} -u \"{s}\"\n", .{ lsregister_bin, rec.path });
            }
        }
    }
    assert(b_count <= 65_536);
    if (!stale_found) {
        try out.writeAll("LaunchServices: no stale Nanospot records found.\n");
    } else if (!prune_stale) {
        try out.writeAll("Run with --prune-stale to unregister stale LaunchServices records.\n");
    }
}

const LsRecord = struct {
    path: []const u8,
    ident: []const u8,
};

fn parseLsBlock(block: []const u8) ?LsRecord {
    var path: []const u8 = "";
    var name: []const u8 = "";
    var display: []const u8 = "";
    var ident: []const u8 = "";
    var lines = std.mem.splitScalar(u8, block, '\n');
    var count: u32 = 0;
    while (count < 256) : (count += 1) {
        const line = std.mem.trimEnd(u8, lines.next() orelse break, "\r");
        if (std.mem.startsWith(u8, line, "path:")) {
            const raw = std.mem.trim(u8, line["path:".len..], " \t");
            path = if (std.mem.lastIndexOf(u8, raw, " (0x")) |idx|
                std.mem.trimEnd(u8, raw[0..idx], " \t")
            else
                raw;
        } else if (std.mem.startsWith(u8, line, "name:")) {
            name = std.mem.trim(u8, line["name:".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "displayName:")) {
            display = std.mem.trim(u8, line["displayName:".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "identifier:")) {
            ident = std.mem.trim(u8, line["identifier:".len..], " \t");
        }
    }
    assert(count <= 256);
    if (path.len == 0) return null;
    const matches = std.mem.endsWith(u8, path, "/Nanospot.app") or
        std.mem.eql(u8, name, "Nanospot") or
        std.mem.eql(u8, display, "Nanospot") or
        std.mem.eql(u8, ident, "com.nanospot.app");
    return if (matches) .{ .path = path, .ident = ident } else null;
}

fn checkFileIndex(
    io: std.Io,
    out: *std.Io.Writer,
    env: *const std.process.Environ.Map,
    require_index: bool,
) !void {
    const home = env.get("HOME") orelse return;
    assert(home.len > 0);
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const index_path = try std.fmt.bufPrint(
        &path_buf,
        "{s}/Library/Application Support/Nanospot/names.flix",
        .{home},
    );
    if (std.Io.Dir.cwd().statFile(io, index_path, .{})) |st| {
        if (st.size > 0) {
            try out.print("File Index: present ({s}, {d} bytes)\n", .{ index_path, st.size });
            return;
        }
    } else |_| {}
    std.debug.print(
        "Warning: File Index missing or empty at {s} " ++
            "(file search will have no rows until Full Disk Access is granted).\n",
        .{index_path},
    );
    if (require_index) std.process.exit(1);
}

fn findPrefixedLine(text: []const u8, prefix: []const u8) ?[]const u8 {
    assert(prefix.len > 0);
    var it = std.mem.splitScalar(u8, text, '\n');
    var count: u32 = 0;
    while (count < 4096) : (count += 1) {
        const raw = it.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
    }
    assert(count <= 4096);
    return null;
}

fn findLineStarting(text: []const u8, prefix: []const u8) ?[]const u8 {
    assert(prefix.len > 0);
    var it = std.mem.splitScalar(u8, text, '\n');
    var count: u32 = 0;
    while (count < 4096) : (count += 1) {
        const raw = it.next() orelse break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, prefix)) return line;
    }
    assert(count <= 4096);
    return null;
}

fn pathExists(path: []const u8) bool {
    if (path.len == 0 or path.len >= std.posix.PATH_MAX) return false;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    var st: std.c.Stat = undefined;
    return std.c.fstatat(
        std.posix.AT.FDCWD,
        z,
        &st,
        std.posix.AT.SYMLINK_NOFOLLOW,
    ) == 0;
}

fn runStep(io: std.Io, cwd: []const u8, argv: []const []const u8) !void {
    assert(cwd.len > 0);
    assert(argv.len > 0);
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .expand_arg0 = .expand,
    });
    errdefer child.kill(io);
    const term = try child.wait(io);
    if (!term.success()) std.process.exit(1);
}

test "hasCryptographicRequirement accepts cdhash and certificate anchors and rejects bare identifier" {
    try std.testing.expect(hasCryptographicRequirement(
        "designated => cdhash H\"0123456789abcdef0123456789abcdef01234567\"",
    ));
    try std.testing.expect(hasCryptographicRequirement(
        "designated => identifier \"com.nanospot.app\" and certificate leaf = H\"deadbeef\"",
    ));
    try std.testing.expect(hasCryptographicRequirement(
        "designated => identifier \"com.nanospot.app\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[subject.OU] = TEAMID",
    ));
    try std.testing.expect(!hasCryptographicRequirement(
        "designated => identifier \"com.nanospot.app\"",
    ));
    try std.testing.expect(!hasCryptographicRequirement(
        "# designated => cdhash H\"0123456789abcdef0123456789abcdef01234567\"",
    ));
    try std.testing.expect(!hasCryptographicRequirement("<missing>"));
}

test "parseArgs handles NANOSPOT_SIGN_IDENTITY and --sign-identity" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    const default_args = [_][:0]const u8{"install-app"};
    const default_opts = parseArgs(&default_args, &env);
    try std.testing.expect(default_opts.sign_identity == null);

    try env.put("NANOSPOT_SIGN_IDENTITY", "");
    const empty_env_opts = parseArgs(&default_args, &env);
    try std.testing.expect(empty_env_opts.sign_identity == null);

    try env.put("NANOSPOT_SIGN_IDENTITY", "Nanospot Local");
    const env_opts = parseArgs(&default_args, &env);
    try std.testing.expectEqualStrings("Nanospot Local", env_opts.sign_identity.?);

    const flag_args = [_][:0]const u8{ "install-app", "zig", "--sign-identity", "Developer ID Application: Test" };
    const flag_opts = parseArgs(&flag_args, &env);
    try std.testing.expectEqualStrings("Developer ID Application: Test", flag_opts.sign_identity.?);

    const eq_args = [_][:0]const u8{ "install-app", "--sign-identity=Local Cert" };
    const eq_opts = parseArgs(&eq_args, &env);
    try std.testing.expectEqualStrings("Local Cert", eq_opts.sign_identity.?);
}
