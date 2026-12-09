const std = @import("std");
const assert = std.debug.assert;

const max_file_bytes = 4 * 1024 * 1024;
const max_violations = 256;

const Rule = enum {
    scripts_in_zig,
    bun_not_npm,
    no_python_or_npm_calls,
    core_imports,
    app_imports,
    app_dependencies,
    camel_case_fn,
    headless_assert,
    doc_references,
    assert_density,

    fn hint(rule: Rule) []const u8 {
        return switch (rule) {
            .scripts_in_zig => "write repository scripts as scripts/*.zig or build.zig steps",
            .bun_not_npm => "use bun: commit bun.lock, not an npm, yarn, or pnpm lockfile",
            .no_python_or_npm_calls => "call bun or bunx, and uv run or uvx, not npm, npx, pip, or python",
            .core_imports => "core/ imports only std, builtin, and its own files",
            .app_imports => "app/ imports only std, builtin, nanoui, nanospot_core, and its own files",
            .app_dependencies => "app/build.zig.zon depends on nanoui alone; core/build.zig.zon on nothing",
            .camel_case_fn => "name functions in camelCase (extern and export names are exempt)",
            .headless_assert => "app/src/main.zig asserts headless on the line after app.run()",
            .doc_references => "a repository path or make target in backticks in markdown must exist",
            .assert_density => "a function body of 6+ lines needs an assert on its preconditions or state transition",
        };
    }
};

const Violation = struct {
    rule: Rule,
    path: []const u8,
    line: u32,
};

const Report = struct {
    items: [max_violations]Violation = undefined,
    len: u32 = 0,
    dropped: u32 = 0,

    fn add(r: *Report, arena: std.mem.Allocator, rule: Rule, path: []const u8, line: u32) !void {
        assert(path.len > 0);
        if (r.len == max_violations) {
            r.dropped += 1;
            return;
        }
        r.items[r.len] = .{ .rule = rule, .path = try arena.dupe(u8, path), .line = line };
        r.len += 1;
        assert(r.len <= max_violations);
    }
};

/// Paths a fresh checkout needs before the pinned Zig exists.
const bootstrap_scripts = [_][]const u8{
    "scripts/install-zig.sh",
    "scripts/tools.sh",
    "scripts/tool-versions.env",
};

const foreign_lockfiles = [_][]const u8{
    "package-lock.json",
    "npm-shrinkwrap.json",
    "yarn.lock",
    "pnpm-lock.yaml",
};

const foreign_commands = [_][]const u8{ "npm", "npx", "pip", "pip3", "python", "python3", "yarn", "pnpm" };

/// Backticked text under these prefixes names a repository path.
const repo_path_prefixes = [_][]const u8{ "app/", "core/", "scripts/", "docs/", "specs/", "plans/", ".github/" };

/// Shortest function body that must carry an assert. Every eval run that added
/// a 6-to-20-line state machine added no asserts while prose asked for two.
const min_asserted_body_lines = 6;

/// Functions that predate the assert rule. The list only shrinks.
const assert_baseline = @import("assert_baseline.zig").entries;

const core_import_names = [_][]const u8{ "std", "builtin" };
const app_import_names = [_][]const u8{ "std", "builtin", "nanoui", "nanospot_core" };

/// Build output, vendored packages, and tool caches hold no authored files.
const skipped_dirs = [_][]const u8{
    ".git",      ".jj",     ".zig-cache", "zig-out",     "zig-pkg", "node_modules",
    ".tools",    ".build",  ".scratch",   ".astro",      "dist",    "Vendor",
    ".hallmark", ".claude", ".agents",    ".impeccable",
};

/// Set by `--print-baseline`: list unbaselined functions instead of failing on them.
var print_baseline = false;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    print_baseline = args.len >= 2 and std.mem.eql(u8, args[1], "--print-baseline");
    var report: Report = .{};
    var files: u32 = 0;

    var root = try std.Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);

    var walker = try root.walkSelectively(arena);
    defer walker.deinit(io);

    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (!contains(&skipped_dirs, entry.basename)) try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file) continue;
        files += 1;
        try checkFile(io, arena, &report, entry.path);
    }
    assert(files > 0);

    for (report.items[0..report.len]) |v| {
        std.debug.print("lint: {s}: {s}:{d}: {s}\n", .{ @tagName(v.rule), v.path, v.line, v.rule.hint() });
    }
    if (report.dropped > 0) std.debug.print("lint: {d} more violations not shown\n", .{report.dropped});
    if (report.len > 0) std.process.exit(1);
    std.debug.print("lint: {d} files, 0 violations\n", .{files});
}

fn checkFile(io: std.Io, arena: std.mem.Allocator, report: *Report, path: []const u8) !void {
    assert(path.len > 0);
    const base = std.fs.path.basename(path);
    assert(base.len > 0);

    if (std.mem.startsWith(u8, path, "scripts/") and !scriptAllowed(path)) {
        try report.add(arena, .scripts_in_zig, path, 0);
    }
    if (contains(&foreign_lockfiles, base)) try report.add(arena, .bun_not_npm, path, 0);

    const zig_scope: ?Rule = if (std.mem.startsWith(u8, path, "core/src/"))
        .core_imports
    else if (std.mem.startsWith(u8, path, "app/src/"))
        .app_imports
    else
        null;
    const is_zig = std.mem.endsWith(u8, path, ".zig");
    const in_zig_tree = zig_scope != null or std.mem.startsWith(u8, path, "scripts/");
    const shells_out = isCommandFile(path);
    const is_zon = std.mem.eql(u8, path, "app/build.zig.zon") or std.mem.eql(u8, path, "core/build.zig.zon");
    const is_main = std.mem.eql(u8, path, "app/src/main.zig");
    // The docs site and demo describe their own source trees, not this repository's.
    const is_doc = std.mem.endsWith(u8, path, ".md") and !std.mem.startsWith(u8, path, "docs/src/") and
        !std.mem.startsWith(u8, path, "docs/demo/");
    if (!(is_zig and in_zig_tree) and !shells_out and !is_zon and !is_doc) return;

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_file_bytes));
    if (is_doc) return checkDocReferences(io, arena, report, path, bytes);

    if (is_zon and !dependenciesAllowed(path, bytes)) try report.add(arena, .app_dependencies, path, 0);
    if (is_main and !headlessAsserted(bytes)) try report.add(arena, .headless_assert, path, 0);
    if (zig_scope != null and !std.mem.startsWith(u8, path, "app/src/tests/")) {
        const Ctx = struct { arena: std.mem.Allocator, report: *Report, path: []const u8 };
        try unassertedFns(bytes, min_asserted_body_lines, Ctx{ .arena = arena, .report = report, .path = path }, struct {
            fn found(c: Ctx, name: []const u8, line: u32) !void {
                if (baselined(c.path, name)) return;
                if (print_baseline) {
                    std.debug.print("    \"{s} {s}\",\n", .{ c.path, name });
                    return;
                }
                try c.report.add(c.arena, .assert_density, c.path, line);
            }
        }.found);
    }

    var line_no: u32 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        if (shells_out and callsForeignTool(line)) {
            try report.add(arena, .no_python_or_npm_calls, path, line_no);
        }
        if (!(is_zig and in_zig_tree)) continue;
        if (snakeCaseFn(line) != null) try report.add(arena, .camel_case_fn, path, line_no);
        if (zig_scope) |scope| {
            const allowed: []const []const u8 = if (scope == .core_imports) &core_import_names else &app_import_names;
            if (foreignImport(line, allowed) != null) try report.add(arena, scope, path, line_no);
        }
    }
}

fn checkDocReferences(
    io: std.Io,
    arena: std.mem.Allocator,
    report: *Report,
    path: []const u8,
    doc: []const u8,
) !void {
    assert(std.mem.endsWith(u8, path, ".md"));
    const makefile = try std.Io.Dir.cwd().readFileAlloc(io, "Makefile", arena, .limited(max_file_bytes));
    assert(makefile.len > 0);

    var line_no: u32 = 0;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        var spans = std.mem.splitScalar(u8, line, '`');
        _ = spans.next();
        while (spans.next()) |span| {
            defer _ = spans.next();
            const ref = docReference(span) orelse continue;
            const found = switch (ref) {
                .path => |p| if (std.Io.Dir.cwd().access(io, p, .{})) true else |_| false,
                .target => |name| makeTargetExists(makefile, name),
            };
            if (!found) try report.add(arena, .doc_references, path, line_no);
        }
    }
}

const DocReference = union(enum) { path: []const u8, target: []const u8 };

/// Classifies one backticked span; null when it names neither a repository path nor a make target.
fn docReference(span: []const u8) ?DocReference {
    if (std.mem.startsWith(u8, span, "make ")) {
        const rest = span["make ".len..];
        const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        if (end == 0) return null;
        return .{ .target = rest[0..end] };
    }
    if (std.mem.indexOfAny(u8, span, " <>*{}$") != null) return null;
    // Build output exists only after a build.
    if (std.mem.indexOf(u8, span, "zig-out") != null) return null;
    const under_prefix = for (repo_path_prefixes) |prefix| {
        if (std.mem.startsWith(u8, span, prefix)) break true;
    } else false;
    const root_doc = std.mem.endsWith(u8, span, ".md") and std.mem.indexOfScalar(u8, span, '/') == null;
    if (!under_prefix and !root_doc) return null;
    // `file.zig:42` and `file.zig:42-50` name a line in the file.
    const end = std.mem.indexOfScalar(u8, span, ':') orelse span.len;
    assert(end <= span.len);
    return .{ .path = span[0..end] };
}

fn makeTargetExists(makefile: []const u8, name: []const u8) bool {
    assert(name.len > 0);
    var lines = std.mem.splitScalar(u8, makefile, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, name) and line.len > name.len and line[name.len] == ':') return true;
    }
    return false;
}

fn baselined(path: []const u8, name: []const u8) bool {
    assert(path.len > 0);
    assert(name.len > 0);
    for (assert_baseline) |entry| {
        const space = std.mem.indexOfScalar(u8, entry, ' ') orelse continue;
        if (std.mem.eql(u8, entry[0..space], path) and std.mem.eql(u8, entry[space + 1 ..], name)) return true;
    }
    return false;
}

fn scriptAllowed(path: []const u8) bool {
    assert(std.mem.startsWith(u8, path, "scripts/"));
    return std.mem.endsWith(u8, path, ".zig") or contains(&bootstrap_scripts, path);
}

/// Files whose lines run as commands: make recipes, shell scripts, CI steps, and npm-style scripts.
fn isCommandFile(path: []const u8) bool {
    assert(path.len > 0);
    if (std.mem.eql(u8, path, "Makefile")) return true;
    if (std.mem.startsWith(u8, path, ".github/workflows/")) return true;
    if (std.mem.endsWith(u8, path, ".sh")) return true;
    return std.mem.eql(u8, std.fs.path.basename(path), "package.json");
}

fn callsForeignTool(line: []const u8) bool {
    for (foreign_commands) |cmd| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, line, from, cmd)) |at| {
            const end = at + cmd.len;
            assert(end <= line.len);
            const left_ok = at == 0 or !isWordByte(line[at - 1]);
            const right_ok = end == line.len or !isWordByte(line[end]);
            if (left_ok and right_ok) return true;
            from = end;
        }
    }
    return false;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/';
}

/// Returns the offending name when `line` declares a function with an underscore in its name.
fn snakeCaseFn(line: []const u8) ?[]const u8 {
    const name = fnDeclName(line) orelse return null;
    return if (std.mem.indexOfScalar(u8, name, '_') != null) name else null;
}

/// Returns the name when `line` starts a Zig function declaration with a body.
fn fnDeclName(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "//")) return null;
    if (std.mem.indexOf(u8, trimmed, "extern ") != null) return null;
    if (std.mem.indexOf(u8, trimmed, "export ") != null) return null;

    var rest = trimmed;
    inline for (.{ "pub ", "inline ", "noinline " }) |prefix| {
        if (std.mem.startsWith(u8, rest, prefix)) rest = rest[prefix.len..];
    }
    if (!std.mem.startsWith(u8, rest, "fn ")) return null;
    rest = rest["fn ".len..];

    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
    if (end == 0 or end == rest.len or rest[end] != '(') return null;
    const name = rest[0..end];
    assert(name.len > 0);
    return name;
}

/// Calls `found` for each function in `source` whose body spans at least
/// `min_body_lines` lines and holds no `assert(`. Type-returning functions
/// (capitalized names) and everything after the first test are skipped.
fn unassertedFns(
    source: []const u8,
    min_body_lines: u32,
    ctx: anytype,
    comptime found: fn (@TypeOf(ctx), name: []const u8, line: u32) anyerror!void,
) !void {
    assert(min_body_lines > 0);
    var buf: [16 * 1024][]const u8 = undefined;
    var lines: std.ArrayList([]const u8) = .initBuffer(&buf);
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| {
        if (lines.items.len == buf.len) return error.FileTooLong;
        lines.appendAssumeCapacity(line);
    }
    assert(lines.items.len <= buf.len);

    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const line = lines.items[i];
        if (std.mem.startsWith(u8, line, "test \"") or std.mem.startsWith(u8, line, "const t = std.testing")) return;
        const name = fnDeclName(line) orelse continue;
        if (std.ascii.isUpper(name[0])) continue;
        const indent = line.len - std.mem.trimStart(u8, line, " \t").len;

        var open = i;
        while (open < lines.items.len and !std.mem.endsWith(u8, std.mem.trimEnd(u8, lines.items[open], " \r"), "{")) {
            if (std.mem.endsWith(u8, std.mem.trimEnd(u8, lines.items[open], " \r"), ";")) break;
            open += 1;
        }
        if (open == lines.items.len or !std.mem.endsWith(u8, std.mem.trimEnd(u8, lines.items[open], " \r"), "{")) continue;

        var close = open + 1;
        var asserted = false;
        while (close < lines.items.len) : (close += 1) {
            const body = lines.items[close];
            const body_indent = body.len - std.mem.trimStart(u8, body, " \t").len;
            if (body_indent == indent and std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \t"), "}")) break;
            if (std.mem.indexOf(u8, body, "assert(") != null) asserted = true;
        }
        assert(close >= open);
        const body_lines: u32 = @intCast(close - open - 1);
        if (!asserted and body_lines >= min_body_lines) try found(ctx, name, @intCast(i + 1));
        i = close;
    }
}

/// Returns the package name when `line` imports a package outside `allowed`.
fn foreignImport(line: []const u8, allowed: []const []const u8) ?[]const u8 {
    assert(allowed.len > 0);
    const marker = "@import(\"";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, marker)) |at| {
        const start = at + marker.len;
        const close = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
        assert(close >= start);
        const name = line[start..close];
        if (!std.mem.endsWith(u8, name, ".zig") and !contains(allowed, name)) return name;
        from = close;
    }
    return null;
}

fn dependenciesAllowed(path: []const u8, zon: []const u8) bool {
    assert(std.mem.endsWith(u8, path, "build.zig.zon"));
    const urls = std.mem.count(u8, zon, ".url");
    if (std.mem.startsWith(u8, path, "core/")) return urls == 0 and std.mem.indexOf(u8, zon, ".path =") == null;
    return urls == 1 and std.mem.indexOf(u8, zon, ".nanoui = .{") != null;
}

/// The headless smoke run must not fall through into code that assumes a window loop ran.
fn headlessAsserted(source: []const u8) bool {
    const call = "app.run();";
    const at = std.mem.indexOf(u8, source, call) orelse return false;
    var lines = std.mem.splitScalar(u8, source[at + call.len ..], '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        return std.mem.eql(u8, trimmed, "std.debug.assert(headless);") or
            std.mem.eql(u8, trimmed, "assert(headless);");
    }
    return false;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |candidate| {
        if (std.mem.eql(u8, candidate, item)) return true;
    }
    return false;
}

const t = std.testing;

test "snakeCaseFn flags underscores and exempts extern, export, and comments" {
    try t.expectEqualStrings("load_rows", snakeCaseFn("    pub fn load_rows(a: u32) void {").?);
    try t.expectEqualStrings("presence_", snakeCaseFn("    fn presence_(s: *Spy) P {").?);
    try t.expectEqual(@as(?[]const u8, null), snakeCaseFn("pub fn loadRows(a: u32) void {"));
    try t.expectEqual(@as(?[]const u8, null), snakeCaseFn("extern \"c\" fn objc_msgSend() void;"));
    try t.expectEqual(@as(?[]const u8, null), snakeCaseFn("export fn ns_search(q: [*]const u8) i32 {"));
    try t.expectEqual(@as(?[]const u8, null), snakeCaseFn("// fn old_name() was removed"));
    try t.expectEqual(@as(?[]const u8, null), snakeCaseFn("const run: *const fn (ctx: ?*anyopaque) void = x;"));
}

test "foreignImport allows own files and listed packages only" {
    try t.expectEqual(@as(?[]const u8, null), foreignImport("const s = @import(\"scan.zig\");", &core_import_names));
    try t.expectEqual(@as(?[]const u8, null), foreignImport("const std = @import(\"std\");", &core_import_names));
    try t.expectEqualStrings("nanoui", foreignImport("const ui = @import(\"nanoui\");", &core_import_names).?);
    try t.expectEqual(@as(?[]const u8, null), foreignImport("const ui = @import(\"nanoui\");", &app_import_names));
    try t.expectEqualStrings("zigimg", foreignImport("const a = @import(\"std\"); const b = @import(\"zigimg\");", &app_import_names).?);
}

test "callsForeignTool matches whole command words only" {
    try t.expect(callsForeignTool("\tnpx astro build"));
    try t.expect(callsForeignTool("run: python3 tools/gen.py"));
    try t.expect(callsForeignTool("    \"build\": \"npm run x\""));
    try t.expect(!callsForeignTool("\tbunx everystate@0.4.1"));
    try t.expect(!callsForeignTool("uv run scripts/x.py"));
    try t.expect(!callsForeignTool("cache: .npmrc-free"));
    try t.expect(!callsForeignTool("pipeline: ok"));
}

test "dependenciesAllowed pins app to nanoui and core to nothing" {
    try t.expect(dependenciesAllowed("app/build.zig.zon", ".dependencies = .{ .nanoui = .{ .url = \"u\" } }"));
    try t.expect(!dependenciesAllowed("app/build.zig.zon", ".nanoui = .{ .url = \"u\" }, .zigimg = .{ .url = \"v\" }"));
    try t.expect(dependenciesAllowed("core/build.zig.zon", ".dependencies = .{}"));
    try t.expect(!dependenciesAllowed("core/build.zig.zon", ".dependencies = .{ .x = .{ .path = \"../x\" } }"));
}

test "headlessAsserted wants the assert right after app.run()" {
    try t.expect(headlessAsserted("    try app.run();\n    std.debug.assert(headless);\n}"));
    try t.expect(headlessAsserted("    try app.run();\n\n    assert(headless);\n"));
    try t.expect(!headlessAsserted("    try app.run();\n    cleanup();\n    std.debug.assert(headless);\n"));
    try t.expect(!headlessAsserted("    try app.start();\n"));
}

test "docReference finds paths and make targets in backticked spans" {
    try t.expectEqualStrings("app/src/main.zig", docReference("app/src/main.zig:773").?.path);
    try t.expectEqualStrings("GLOSSARY.md", docReference("GLOSSARY.md").?.path);
    try t.expectEqualStrings("check", docReference("make check").?.target);
    try t.expectEqualStrings("bench-nanoui-memory", docReference("make bench-nanoui-memory BASE=x").?.target);
    try t.expectEqual(@as(?DocReference, null), docReference("app/zig-pkg/<hash>/"));
    try t.expectEqual(@as(?DocReference, null), docReference("app/zig-out/Nanospot.app"));
    try t.expectEqual(@as(?DocReference, null), docReference("chrome.tone(theme).secondary"));
    try t.expectEqual(@as(?DocReference, null), docReference("~/.config/agent-guidance/languages/zig.md"));
}

test "unassertedFns flags long unasserted bodies only" {
    const src =
        \\pub fn step(p: *P, active: ?bool) Step {
        \\    switch (p.phase) {
        \\        .idle => return .none,
        \\        .a => return .poll,
        \\        .b => return .post,
        \\    }
        \\    unreachable;
        \\}
        \\fn guarded(
        \\    p: *P,
        \\) void {
        \\    assert(p.len > 0);
        \\    p.a();
        \\    p.b();
        \\    p.c();
        \\    p.d();
        \\    p.e();
        \\}
        \\fn short() void {
        \\    x();
        \\}
        \\pub fn Generic(comptime T: type) type {
        \\    return struct {
        \\        a: T,
        \\        b: T,
        \\        c: T,
        \\        d: T,
        \\    };
        \\}
        \\test "x" {}
        \\fn helperAfterTests() void {
        \\    a(); b(); c(); d(); e(); f(); g();
        \\}
    ;
    const Seen = struct {
        names: [4][]const u8 = undefined,
        len: usize = 0,
        fn add(s: *@This(), name: []const u8, line: u32) !void {
            try t.expect(line > 0);
            s.names[s.len] = name;
            s.len += 1;
        }
    };
    var seen: Seen = .{};
    try unassertedFns(src, 6, &seen, Seen.add);
    try t.expectEqual(@as(usize, 1), seen.len);
    try t.expectEqualStrings("step", seen.names[0]);
}

test "makeTargetExists matches rule lines only" {
    const mk = "check:\n\t@status=0\nlint:\n\tzig run x\n";
    try t.expect(makeTargetExists(mk, "check"));
    try t.expect(makeTargetExists(mk, "lint"));
    try t.expect(!makeTargetExists(mk, "test"));
    try t.expect(!makeTargetExists(mk, "chec"));
}

test "scriptAllowed keeps bootstrap shell and Zig scripts" {
    try t.expect(scriptAllowed("scripts/lint_rules.zig"));
    try t.expect(scriptAllowed("scripts/install-zig.sh"));
    try t.expect(!scriptAllowed("scripts/build-app-icon.sh"));
    try t.expect(!scriptAllowed("scripts/gen.py"));
}
