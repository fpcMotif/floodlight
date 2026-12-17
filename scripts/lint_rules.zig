const std = @import("std");
const assert = std.debug.assert;

const Violation = struct {
    path: []const u8,
    line: usize,
    rule: []const u8,
    detail: []const u8,
};

const Checker = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    violations: std.ArrayList(Violation) = .empty,

    fn add(c: *Checker, path: []const u8, line: usize, rule: []const u8, detail: []const u8) !void {
        assert(path.len > 0);
        assert(rule.len > 0);
        try c.violations.append(c.gpa, .{
            .path = try c.gpa.dupe(u8, path),
            .line = line,
            .rule = try c.gpa.dupe(u8, rule),
            .detail = try c.gpa.dupe(u8, detail),
        });
    }

    fn readRel(c: *Checker, rel: []const u8) !?[]u8 {
        const full = try std.fs.path.join(c.gpa, &.{ c.root, rel });
        defer c.gpa.free(full);
        return std.Io.Dir.cwd().readFileAlloc(c.io, full, c.gpa, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
    }

    fn existsRel(c: *Checker, rel: []const u8) bool {
        const clean = std.mem.trimEnd(u8, rel, "/");
        if (clean.len == 0) return false;
        const full = std.fs.path.join(c.gpa, &.{ c.root, clean }) catch return false;
        defer c.gpa.free(full);
        _ = std.Io.Dir.cwd().statFile(c.io, full, .{}) catch {
            var d = std.Io.Dir.openDirAbsolute(c.io, full, .{}) catch return false;
            d.close(c.io);
            return true;
        };
        return true;
    }

    fn collectZigFiles(c: *Checker, rel_dir: []const u8, out: *std.ArrayList([]const u8)) !void {
        const full_dir = try std.fs.path.join(c.gpa, &.{ c.root, rel_dir });
        defer c.gpa.free(full_dir);
        var dir = try std.Io.Dir.openDirAbsolute(c.io, full_dir, .{ .iterate = true });
        defer dir.close(c.io);
        var it = dir.iterate();
        var count: u32 = 0;
        while (count < 4096) : (count += 1) {
            const ent = (try it.next(c.io)) orelse break;
            const child_rel = try std.fs.path.join(c.gpa, &.{ rel_dir, ent.name });
            if (ent.kind == .directory) {
                defer c.gpa.free(child_rel);
                try c.collectZigFiles(child_rel, out);
            } else if (ent.kind == .file and std.mem.endsWith(u8, ent.name, ".zig")) {
                try out.append(c.gpa, child_rel);
            } else {
                c.gpa.free(child_rel);
            }
        }
        assert(count < 4096);
    }

    fn collectDocFiles(c: *Checker, rel_dir: []const u8, out: *std.ArrayList([]const u8)) !void {
        const full_dir = try std.fs.path.join(c.gpa, &.{ c.root, rel_dir });
        defer c.gpa.free(full_dir);
        var dir = std.Io.Dir.openDirAbsolute(c.io, full_dir, .{ .iterate = true }) catch return;
        defer dir.close(c.io);
        var it = dir.iterate();
        var count: u32 = 0;
        while (count < 1024) : (count += 1) {
            const ent = (try it.next(c.io)) orelse break;
            const child_rel = try std.fs.path.join(c.gpa, &.{ rel_dir, ent.name });
            if (ent.kind == .directory) {
                defer c.gpa.free(child_rel);
                try c.collectDocFiles(child_rel, out);
            } else if (ent.kind == .file and (std.mem.endsWith(u8, ent.name, ".md") or std.mem.endsWith(u8, ent.name, ".mdx"))) {
                try out.append(c.gpa, child_rel);
            } else {
                c.gpa.free(child_rel);
            }
        }
        assert(count < 1024);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const arena = init.arena.allocator();
    const root = try std.process.currentPathAlloc(init.io, arena);
    assert(root.len > 0);

    var checker: Checker = .{ .gpa = gpa, .io = init.io, .root = root };
    defer {
        for (checker.violations.items) |v| {
            gpa.free(v.path);
            gpa.free(v.rule);
            gpa.free(v.detail);
        }
        checker.violations.deinit(gpa);
    }

    var core_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (core_files.items) |p| gpa.free(p);
        core_files.deinit(gpa);
    }
    try checker.collectZigFiles("core/src", &core_files);

    var app_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (app_files.items) |p| gpa.free(p);
        app_files.deinit(gpa);
    }
    try checker.collectZigFiles("app/src", &app_files);

    try checkCoreDependencies(&checker, core_files.items);
    try checkAppDependencies(&checker, app_files.items);
    try checkScriptsAllowlist(&checker);
    try checkPackageTooling(&checker);
    try checkCamelCaseFunctions(&checker, core_files.items);
    try checkCamelCaseFunctions(&checker, app_files.items);
    try checkMainHeadlessAssert(&checker);
    try checkBoundaryAssertions(&checker);
    try checkPerFrameAllocations(&checker);
    try checkDesignTokensAndColors(&checker, app_files.items);
    try checkDocPathReferences(&checker);
    try checkRootDocBudget(&checker);

    if (checker.violations.items.len > 0) {
        for (checker.violations.items) |v| {
            std.debug.print("{s}:{d}: [{s}] {s}\n", .{ v.path, v.line, v.rule, v.detail });
        }
        std.debug.print("lint: {d} violation(s) found\n", .{checker.violations.items.len});
        std.process.exit(1);
    }
    std.debug.print("lint: all repository rules passed ({d} core files, {d} app files)\n", .{ core_files.items.len, app_files.items.len });
}

fn checkCoreDependencies(c: *Checker, core_files: []const []const u8) !void {
    if (try c.readRel("core/build.zig.zon")) |zon| {
        defer c.gpa.free(zon);
        var line_no: usize = 0;
        var in_deps = false;
        var it = std.mem.splitScalar(u8, zon, '\n');
        while (it.next()) |line| {
            line_no += 1;
            const trimmed = std.mem.trim(u8, stripComment(line), " \t\r");
            if (std.mem.startsWith(u8, trimmed, ".dependencies")) {
                if (std.mem.indexOf(u8, trimmed, ".{}") == null) in_deps = true;
                continue;
            }
            if (!in_deps) continue;
            if (std.mem.eql(u8, trimmed, "},")) {
                in_deps = false;
                continue;
            }
            if (trimmed.len > 0) {
                try c.add("core/build.zig.zon", line_no, "core-no-deps", "core/ must stay free of external dependencies");
            }
        }
    }
    const allowed = [_][]const u8{ "std", "builtin" };
    for (core_files) |rel| {
        try checkFileImports(c, rel, &allowed, "core-no-deps");
    }
}

fn checkAppDependencies(c: *Checker, app_files: []const []const u8) !void {
    if (try c.readRel("app/build.zig.zon")) |zon| {
        defer c.gpa.free(zon);
        var line_no: usize = 0;
        var in_deps = false;
        var it = std.mem.splitScalar(u8, zon, '\n');
        while (it.next()) |line| {
            line_no += 1;
            const trimmed = std.mem.trim(u8, stripComment(line), " \t\r");
            if (std.mem.startsWith(u8, trimmed, ".dependencies")) {
                in_deps = true;
                continue;
            }
            if (!in_deps) continue;
            if (std.mem.eql(u8, trimmed, "},")) {
                in_deps = false;
                continue;
            }
            if (std.mem.startsWith(u8, trimmed, ".") and std.mem.indexOf(u8, trimmed, "= .{") != null) {
                if (!std.mem.startsWith(u8, trimmed, ".nanoui")) {
                    try c.add("app/build.zig.zon", line_no, "app-deps", "app/build.zig.zon allows only nanoui as an external Zig dependency");
                }
            }
        }
    }
    const allowed = [_][]const u8{ "std", "builtin", "nanoui", "nanospot_core", "app_icon_png" };
    for (app_files) |rel| {
        try checkFileImports(c, rel, &allowed, "app-deps");
    }
}

fn checkFileImports(c: *Checker, rel: []const u8, allowed: []const []const u8, rule: []const u8) !void {
    const content = (try c.readRel(rel)) orelse return;
    defer c.gpa.free(content);
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        line_no += 1;
        const code = stripComment(line);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, "@import(\"")) |idx| {
            const start = idx + "@import(\"".len;
            const end = std.mem.indexOfScalarPos(u8, code, start, '"') orelse break;
            const target = code[start..end];
            pos = end + 1;
            if (std.mem.endsWith(u8, target, ".zig")) continue;
            var ok = false;
            for (allowed) |a| {
                if (std.mem.eql(u8, target, a)) {
                    ok = true;
                    break;
                }
            }
            if (!ok) {
                const msg = try std.fmt.allocPrint(c.gpa, "forbidden @import(\"{s}\")", .{target});
                defer c.gpa.free(msg);
                try c.add(rel, line_no, rule, msg);
            }
        }
    }
}

fn checkScriptsAllowlist(c: *Checker) !void {
    const full = try std.fs.path.join(c.gpa, &.{ c.root, "scripts" });
    defer c.gpa.free(full);
    var dir = try std.Io.Dir.openDirAbsolute(c.io, full, .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    const bootstrap_allowed = [_][]const u8{ "install-zig.sh", "tools.sh", "tool-versions.env" };
    var count: u32 = 0;
    while (count < 256) : (count += 1) {
        const ent = (try it.next(c.io)) orelse break;
        if (std.mem.endsWith(u8, ent.name, ".zig") and ent.kind == .file) continue;
        var ok = false;
        if (ent.kind == .file) {
            for (bootstrap_allowed) |name| {
                if (std.mem.eql(u8, ent.name, name)) {
                    ok = true;
                    break;
                }
            }
        }
        if (!ok) {
            const rel = try std.fs.path.join(c.gpa, &.{ "scripts", ent.name });
            defer c.gpa.free(rel);
            try c.add(rel, 1, "zig-scripts-only", "post-bootstrap repository scripts must be scripts/*.zig");
        }
    }
    assert(count < 256);
}

fn checkPackageTooling(c: *Checker) !void {
    const forbidden_locks = [_][]const u8{
        "docs/package-lock.json",
        "docs/yarn.lock",
        "docs/demo/package-lock.json",
        "docs/demo/yarn.lock",
    };
    for (forbidden_locks) |lock_rel| {
        if (c.existsRel(lock_rel)) {
            try c.add(lock_rel, 1, "bun-only-docs", "docs/ must use bun.lock instead of npm or yarn lockfiles");
        }
    }

    var scan_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (scan_files.items) |p| c.gpa.free(p);
        scan_files.deinit(c.gpa);
    }
    try scan_files.append(c.gpa, try c.gpa.dupe(u8, "Makefile"));
    try scan_files.append(c.gpa, try c.gpa.dupe(u8, ".github/workflows/ci.yml"));
    try scan_files.append(c.gpa, try c.gpa.dupe(u8, ".github/workflows/pages.yml"));

    const scripts_dir = try std.fs.path.join(c.gpa, &.{ c.root, "scripts" });
    defer c.gpa.free(scripts_dir);
    var dir = try std.Io.Dir.openDirAbsolute(c.io, scripts_dir, .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    var count: u32 = 0;
    while (count < 256) : (count += 1) {
        const ent = (try it.next(c.io)) orelse break;
        if (ent.kind != .file) continue;
        if (std.mem.eql(u8, ent.name, "lint_rules.zig")) continue;
        try scan_files.append(c.gpa, try std.fs.path.join(c.gpa, &.{ "scripts", ent.name }));
    }

    const forbidden_cmds = [_][]const u8{ "python3", "python", "pip3", "pip", "npm", "npx" };
    for (scan_files.items) |rel| {
        const content = (try c.readRel(rel)) orelse continue;
        defer c.gpa.free(content);
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            if (std.mem.endsWith(u8, rel, ".zig") and std.mem.startsWith(u8, trimmed, "//")) continue;
            for (forbidden_cmds) |cmd| {
                if (hasWordToken(line, cmd)) {
                    const msg = try std.fmt.allocPrint(c.gpa, "forbidden tool invocation '{s}' (use uv/bun/zig)", .{cmd});
                    defer c.gpa.free(msg);
                    try c.add(rel, line_no, "tooling-policy", msg);
                }
            }
        }
    }
}

fn checkCamelCaseFunctions(c: *Checker, files: []const []const u8) !void {
    for (files) |rel| {
        const content = (try c.readRel(rel)) orelse continue;
        defer c.gpa.free(content);
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            const trimmed = std.mem.trimStart(u8, stripComment(line), " \t");
            if (trimmed.len == 0) continue;
            if (std.mem.startsWith(u8, trimmed, "export ") or std.mem.startsWith(u8, trimmed, "extern ")) continue;
            const fn_rest: ?[]const u8 = if (std.mem.startsWith(u8, trimmed, "pub inline fn "))
                trimmed["pub inline fn ".len..]
            else if (std.mem.startsWith(u8, trimmed, "pub fn "))
                trimmed["pub fn ".len..]
            else if (std.mem.startsWith(u8, trimmed, "inline fn "))
                trimmed["inline fn ".len..]
            else if (std.mem.startsWith(u8, trimmed, "fn "))
                trimmed["fn ".len..]
            else
                null;
            const rest = fn_rest orelse continue;
            const paren = std.mem.indexOfScalar(u8, rest, '(') orelse continue;
            const name = std.mem.trim(u8, rest[0..paren], " \t");
            if (name.len == 0) continue;
            if (hasInternalUnderscore(name)) {
                const msg = try std.fmt.allocPrint(c.gpa, "function '{s}' must be camelCase", .{name});
                defer c.gpa.free(msg);
                try c.add(rel, line_no, "zig-camel-case", msg);
            }
        }
    }
}

fn checkMainHeadlessAssert(c: *Checker) !void {
    const content = (try c.readRel("app/src/main.zig")) orelse {
        try c.add("app/src/main.zig", 1, "main-headless-assert", "app/src/main.zig missing");
        return;
    };
    defer c.gpa.free(content);
    const run_idx = std.mem.indexOf(u8, content, "app.run()") orelse {
        try c.add("app/src/main.zig", 1, "main-headless-assert", "expected app.run() call in main.zig");
        return;
    };
    const tail = content[run_idx..];
    const fn_end = std.mem.indexOf(u8, tail, "\n}") orelse tail.len;
    const after_run = tail[0..fn_end];
    if (std.mem.indexOf(u8, after_run, "std.debug.assert(headless)") == null and
        std.mem.indexOf(u8, after_run, "assert(headless)") == null)
    {
        try c.add("app/src/main.zig", 1, "main-headless-assert", "must assert headless after app.run() returns");
    }
}

fn checkBoundaryAssertions(c: *Checker) !void {
    const required_modules = [_][]const u8{
        "core/src/c_api.zig",
        "core/src/file_index.zig",
        "core/src/index.zig",
        "core/src/mask.zig",
        "core/src/match.zig",
        "core/src/properties.zig",
        "core/src/scan.zig",
        "core/src/search.zig",
        "core/src/slash.zig",
        "core/src/sys.zig",
        "app/src/presence.zig",
        "app/src/panel.zig",
        "app/src/list.zig",
        "app/src/search.zig",
        "app/src/shell.zig",
        "app/src/board.zig",
        "app/src/clipboard/model.zig",
        "app/src/clipboard/store.zig",
        "app/src/mac/bundle_info.zig",
        "app/src/mac/folder_watch.zig",
        "app/src/mac/pasteboard.zig",
        "app/src/mac/system.zig",
        "app/src/mac/window.zig",
    };
    for (required_modules) |rel| {
        const content = (try c.readRel(rel)) orelse continue;
        defer c.gpa.free(content);
        const count = countWordCalls(content, "assert(");
        if (count < 2) {
            const msg = try std.fmt.allocPrint(c.gpa, "expected >= 2 assertions in boundary/state module, found {d}", .{count});
            defer c.gpa.free(msg);
            try c.add(rel, 1, "boundary-assertions", msg);
        }
    }
}

fn checkPerFrameAllocations(c: *Checker) !void {
    const view_rel = "app/src/panel/view.zig";
    const content = (try c.readRel(view_rel)) orelse return;
    defer c.gpa.free(content);
    const banned = [_][]const u8{ "gpa", "page_allocator", "smp_allocator", "c_allocator", "child_allocator" };
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        const code = stripComment(line);
        for (banned) |tok| {
            if (hasWordToken(code, tok)) {
                const msg = try std.fmt.allocPrint(c.gpa, "per-frame view must not use '{s}'", .{tok});
                defer c.gpa.free(msg);
                try c.add(view_rel, line_no, "no-frame-gpa", msg);
            }
        }
    }
}

fn checkDesignTokensAndColors(c: *Checker, app_files: []const []const u8) !void {
    for (app_files) |rel| {
        if (std.mem.eql(u8, rel, "app/src/chrome.zig")) continue;
        if (std.mem.startsWith(u8, rel, "app/src/tests/")) continue;
        const content = (try c.readRel(rel)) orelse continue;
        defer c.gpa.free(content);
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            const code = stripComment(line);
            if (std.mem.indexOf(u8, code, ".hex(") != null) {
                try c.add(rel, line_no, "theme-color-tokens", "raw .hex() colors must live in app/src/chrome.zig");
            }
        }
    }

    const ui_views = [_][]const u8{
        "app/src/panel/view.zig",
        "app/src/board.zig",
        "app/src/permission.zig",
        "app/src/settings.zig",
        "app/src/chrome.zig",
    };
    for (ui_views) |rel| {
        const content = (try c.readRel(rel)) orelse continue;
        defer c.gpa.free(content);
        try checkViewDesignTokens(c, rel, content, std.mem.eql(u8, rel, "app/src/chrome.zig"));
    }
}

fn checkViewDesignTokens(c: *Checker, rel: []const u8, content: []const u8, is_chrome: bool) !void {
    const layout_methods = [_][]const u8{
        ".w(",
        ".h(",
        ".p(",
        ".px(",
        ".py(",
        ".pt(",
        ".pb(",
        ".pl(",
        ".pr(",
        ".gap(",
        ".rounded(",
        ".size(",
        ".minW(",
        ".minH(",
        ".maxW(",
        ".maxH(",
        ".borderW(",
    };
    const opacity_methods = [_][]const u8{
        ".alpha(",
        ".opacity(",
    };
    const layout_fields = [_][]const u8{
        ".size = ",
        ".width = ",
        ".height = ",
        ".max_width = ",
        ".max_height = ",
        ".min_width = ",
        ".min_height = ",
        ".radius = ",
    };

    var brace_depth: usize = 0;
    var token_block_depth: ?usize = null;
    var hex_block_depth: ?usize = null;

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        const code = stripComment(line);
        const trimmed = std.mem.trim(u8, code, " \t\r");

        var in_token_table = token_block_depth != null;
        var in_hex_table = hex_block_depth != null;
        if (is_chrome and brace_depth == 0) {
            if (isChromeTokenDecl(trimmed)) {
                in_token_table = true;
                if (std.mem.indexOfScalar(u8, code, '{') != null) token_block_depth = brace_depth;
            }
            if (isChromeHexDecl(trimmed)) {
                in_hex_table = true;
                if (std.mem.indexOfScalar(u8, code, '{') != null) hex_block_depth = brace_depth;
            }
        }

        if (is_chrome and !in_hex_table and std.mem.indexOf(u8, code, ".hex(") != null) {
            try c.add(rel, line_no, "theme-color-tokens", "raw .hex() colors in app/src/chrome.zig must live in tone() or hue()");
        }

        if (!in_token_table) {
            for (layout_methods) |m| {
                if (hasRawNumericArg(code, m, false)) {
                    try c.add(rel, line_no, "layout-tokens", "use metrics/space/board_metrics tokens instead of raw layout literals");
                    break;
                }
            }
            for (opacity_methods) |m| {
                if (hasRawNumericArg(code, m, true)) {
                    try c.add(rel, line_no, "layout-tokens", "use fill/metrics opacity tokens instead of raw opacity/alpha literals");
                    break;
                }
            }
            for (layout_fields) |f| {
                var pos: usize = 0;
                while (std.mem.indexOfPos(u8, code, pos, f)) |idx| {
                    const after = idx + f.len;
                    if (after < code.len and code[after] >= '1' and code[after] <= '9') {
                        try c.add(rel, line_no, "layout-tokens", "use metrics/type_size/board_metrics tokens instead of raw layout literals");
                        break;
                    }
                    pos = after;
                }
            }
        }

        brace_depth = updateBraceDepth(brace_depth, code);
        if (token_block_depth) |d| if (brace_depth <= d) {
            token_block_depth = null;
        };
        if (hex_block_depth) |d| if (brace_depth <= d) {
            hex_block_depth = null;
        };
    }
}

fn isChromeTokenDecl(trimmed: []const u8) bool {
    const decls = [_][]const u8{
        "pub const metrics = struct",
        "const metrics = struct",
        "pub const space = struct",
        "const space = struct",
        "pub const type_size = struct",
        "const type_size = struct",
        "pub const fill = struct",
        "const fill = struct",
        "pub const RowWash = struct",
        "const RowWash = struct",
        "pub fn tone(",
        "fn tone(",
        "pub fn hue(",
        "fn hue(",
    };
    for (decls) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

fn isChromeHexDecl(trimmed: []const u8) bool {
    const decls = [_][]const u8{
        "pub fn tone(",
        "fn tone(",
        "pub fn hue(",
        "fn hue(",
    };
    for (decls) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

fn updateBraceDepth(depth: usize, code: []const u8) usize {
    var d = depth;
    var in_string = false;
    var in_char = false;
    var escape = false;
    for (code) |ch| {
        if (in_string) {
            if (escape) {
                escape = false;
            } else if (ch == '\\') {
                escape = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        if (in_char) {
            if (escape) {
                escape = false;
            } else if (ch == '\\') {
                escape = true;
            } else if (ch == '\'') {
                in_char = false;
            }
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '\'' => in_char = true,
            '{' => d += 1,
            '}' => d -|= 1,
            else => {},
        }
    }
    return d;
}

fn hasRawNumericArg(code: []const u8, method: []const u8, allow_unit_sentinels: bool) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, code, pos, method)) |idx| {
        const after = idx + method.len;
        const arg_end = findClosingParen(code, after);
        if (sliceHasRawNumericLiteral(code[after..arg_end], allow_unit_sentinels)) return true;
        pos = after;
    }
    return false;
}

fn findClosingParen(code: []const u8, start: usize) usize {
    var depth: usize = 1;
    var in_string = false;
    var escape = false;
    var i = start;
    while (i < code.len) : (i += 1) {
        const ch = code[i];
        if (in_string) {
            if (escape) {
                escape = false;
            } else if (ch == '\\') {
                escape = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        if (ch == '"') {
            in_string = true;
        } else if (ch == '(') {
            depth += 1;
        } else if (ch == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return code.len;
}

fn sliceHasRawNumericLiteral(slice: []const u8, allow_unit_sentinels: bool) bool {
    var in_string = false;
    var escape = false;
    var i: usize = 0;
    while (i < slice.len) {
        const ch = slice[i];
        if (in_string) {
            if (escape) {
                escape = false;
            } else if (ch == '\\') {
                escape = true;
            } else if (ch == '"') {
                in_string = false;
            }
            i += 1;
            continue;
        }
        if (ch == '"') {
            in_string = true;
            i += 1;
            continue;
        }
        if (std.ascii.isDigit(ch) and (i == 0 or !isIdentChar(slice[i - 1]))) {
            const start = i;
            while (i < slice.len and (std.ascii.isAlphanumeric(slice[i]) or slice[i] == '.' or slice[i] == '_')) : (i += 1) {}
            const lit = slice[start..i];
            if (allow_unit_sentinels and (std.mem.eql(u8, lit, "0") or std.mem.eql(u8, lit, "1"))) {
                continue;
            }
            return true;
        }
        i += 1;
    }
    return false;
}

fn checkDocPathReferences(c: *Checker) !void {
    var doc_files: std.ArrayList([]const u8) = .empty;
    defer {
        for (doc_files.items) |p| c.gpa.free(p);
        doc_files.deinit(c.gpa);
    }
    if (c.existsRel("README.md")) try doc_files.append(c.gpa, try c.gpa.dupe(u8, "README.md"));
    if (c.existsRel("CLAUDE.md")) try doc_files.append(c.gpa, try c.gpa.dupe(u8, "CLAUDE.md"));
    try c.collectDocFiles("docs/src/content/docs", &doc_files);

    const prefixes = [_][]const u8{
        "scripts/",
        "app/src/",
        "core/",
        "docs/adr/",
        "docs/specs/",
        "docs/state-machines",
        "plans/",
        ".agents/",
    };
    const makefile_content = try c.readRel("Makefile");
    defer if (makefile_content) |m| c.gpa.free(m);

    for (doc_files.items) |rel| {
        const content = (try c.readRel(rel)) orelse continue;
        defer c.gpa.free(content);
        var line_no: usize = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            line_no += 1;
            var pos: usize = 0;
            while (std.mem.indexOfScalarPos(u8, line, pos, '`')) |open| {
                const close = std.mem.indexOfScalarPos(u8, line, open + 1, '`') orelse break;
                const span = line[open + 1 .. close];
                pos = close + 1;
                if (makefile_content) |mk| {
                    if (std.mem.startsWith(u8, span, "make ")) {
                        const rest = std.mem.trim(u8, span["make ".len..], " \t");
                        const target_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
                        const target = rest[0..target_end];
                        if (target.len > 0 and !hasMakefileTarget(mk, target)) {
                            const msg = try std.fmt.allocPrint(c.gpa, "unknown Makefile target `make {s}`", .{target});
                            defer c.gpa.free(msg);
                            try c.add(rel, line_no, "makefile-target-exists", msg);
                        }
                    }
                }
                const norm = normalizeRepoRef(span);
                if (!isCheckableRepoPath(norm, &prefixes)) continue;
                if (!c.existsRel(norm)) {
                    const msg = try std.fmt.allocPrint(c.gpa, "missing referenced path `{s}`", .{norm});
                    defer c.gpa.free(msg);
                    try c.add(rel, line_no, "doc-path-exists", msg);
                }
            }
            var link_pos: usize = 0;
            while (std.mem.indexOfPos(u8, line, link_pos, "](")) |mid| {
                const start = mid + "](".len;
                const close = std.mem.indexOfScalarPos(u8, line, start, ')') orelse break;
                link_pos = close + 1;
                const raw = std.mem.trim(u8, line[start..close], " \t");
                const space_end = std.mem.indexOfAny(u8, raw, " \t") orelse raw.len;
                const norm = normalizeRepoRef(raw[0..space_end]);
                if (!isCheckableRepoPath(norm, &prefixes)) continue;
                if (!c.existsRel(norm)) {
                    const msg = try std.fmt.allocPrint(c.gpa, "missing linked path `{s}`", .{norm});
                    defer c.gpa.free(msg);
                    try c.add(rel, line_no, "doc-path-exists", msg);
                }
            }
        }
    }
}

fn checkRootDocBudget(c: *Checker) !void {
    const content = (try c.readRel("CLAUDE.md")) orelse {
        try c.add("CLAUDE.md", 1, "root-doc-budget", "CLAUDE.md must exist");
        return;
    };
    defer c.gpa.free(content);
    if (content.len > 512) {
        const msg = try std.fmt.allocPrint(c.gpa, "CLAUDE.md is {d} bytes (budget <= 512)", .{content.len});
        defer c.gpa.free(msg);
        try c.add("CLAUDE.md", 1, "root-doc-budget", msg);
    }
}

fn hasMakefileTarget(mk: []const u8, target: []const u8) bool {
    var lines = std.mem.splitScalar(u8, mk, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, target) and
            trimmed.len > target.len and
            trimmed[target.len] == ':')
        {
            return true;
        }
    }
    return false;
}

fn normalizeRepoRef(raw: []const u8) []const u8 {
    var s = raw;
    const gh_prefixes = [_][]const u8{
        "https://github.com/fpcMotif/nanospot/blob/main/",
        "https://github.com/fpcMotif/nanospot/tree/main/",
    };
    for (gh_prefixes) |gh| {
        if (std.mem.startsWith(u8, s, gh)) {
            s = s[gh.len..];
            break;
        }
    }
    if (std.mem.indexOfScalar(u8, s, '#')) |hash| s = s[0..hash];
    if (std.mem.startsWith(u8, s, "./")) s = s[2..];
    return std.mem.trimEnd(u8, s, "/");
}

fn isCheckableRepoPath(span: []const u8, prefixes: []const []const u8) bool {
    if (span.len == 0 or std.mem.indexOfAny(u8, span, " \t*<>{}|") != null) return false;
    if (std.mem.indexOf(u8, span, "...") != null) return false;
    if (std.mem.eql(u8, span, "GLOSSARY.md")) return true;
    if (std.mem.eql(u8, span, "skills-lock.json")) return true;
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, span, p)) return true;
    }
    return false;
}

fn stripComment(line: []const u8) []const u8 {
    var in_string = false;
    var escape = false;
    for (line, 0..) |ch, i| {
        if (in_string) {
            if (escape) {
                escape = false;
            } else if (ch == '\\') {
                escape = true;
            } else if (ch == '"') {
                in_string = false;
            }
            continue;
        }
        if (ch == '"') {
            in_string = true;
        } else if (ch == '/' and i + 1 < line.len and line[i + 1] == '/') {
            return line[0..i];
        }
    }
    return line;
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn hasWordToken(line: []const u8, word: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, line, pos, word)) |idx| {
        const before_ok = idx == 0 or !isIdentChar(line[idx - 1]);
        const after = idx + word.len;
        const after_ok = after >= line.len or !isIdentChar(line[after]);
        if (before_ok and after_ok) return true;
        pos = after;
    }
    return false;
}

fn hasInternalUnderscore(name: []const u8) bool {
    for (name, 0..) |ch, i| {
        if (ch == '_' and i > 0 and i + 1 < name.len) {
            if (std.ascii.isAlphanumeric(name[i - 1]) and std.ascii.isAlphanumeric(name[i + 1])) return true;
        }
    }
    return false;
}

fn countWordCalls(content: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const code = stripComment(line);
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, needle)) |idx| {
            const before_ok = idx == 0 or (!std.ascii.isAlphanumeric(code[idx - 1]) and code[idx - 1] != '_');
            if (before_ok) count += 1;
            pos = idx + needle.len;
        }
    }
    return count;
}

test "design token lint catches raw opacity, alpha, borderW, sizing, and chrome.zig builder literals" {
    const t = std.testing;
    var checker: Checker = .{ .gpa = t.allocator, .io = t.io, .root = "." };
    defer {
        for (checker.violations.items) |v| {
            t.allocator.free(v.path);
            t.allocator.free(v.rule);
            t.allocator.free(v.detail);
        }
        checker.violations.deinit(t.allocator);
    }

    const view_good =
        \\const a = ui.div(c).minW(metrics.key_chip_size).maxH(metrics.list_height).borderW(metrics.hairline);
        \\const b = ui.div(c).opacity(if (enabled) 1 else metrics.empty_chip_opacity).bg(th.muted.alpha(0));
        \\const d = ui.div(c).opacity(0).bg(th.text.alpha(1));
    ;
    try checkViewDesignTokens(&checker, "app/src/board.zig", view_good, false);
    try t.expectEqual(@as(usize, 0), checker.violations.items.len);

    const view_bad =
        \\const a = ui.div(c).alpha(0.5);
        \\const b = ui.div(c).opacity(0.4);
        \\const d = ui.div(c).borderW(1);
        \\const e = ui.div(c).minW(24);
        \\const f = ui.div(c).minH(12);
        \\const g = ui.div(c).maxW(300);
        \\const h = ui.div(c).maxH(200);
    ;
    try checkViewDesignTokens(&checker, "app/src/board.zig", view_bad, false);
    try t.expectEqual(@as(usize, 7), checker.violations.items.len);

    const chrome_src =
        \\pub const metrics = struct {
        \\    pub const width: f32 = 760;
        \\};
        \\pub const fill = struct {
        \\    pub const card: f32 = 0.12;
        \\};
        \\pub fn tone(th: ui.Theme) Tone {
        \\    return .{ .secondary = .hex(0x55555a) };
        \\}
        \\const RowWash = struct {
        \\    const light: RowWash = .{ .selected = 0.08 };
        \\};
        \\pub fn goodBuilder(c: *ui.Context) void {
        \\    _ = ui.div(c).minW(metrics.width).bg(th.muted.alpha(0)).opacity(1);
        \\}
        \\pub fn badBuilder(c: *ui.Context) void {
        \\    _ = ui.div(c).minW(24).bg(th.muted.alpha(0.3));
        \\}
    ;
    const before = checker.violations.items.len;
    try checkViewDesignTokens(&checker, "app/src/chrome.zig", chrome_src, true);
    try t.expectEqual(before + 2, checker.violations.items.len);
}
