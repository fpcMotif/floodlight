const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const nanoui = b.dependency("nanoui", .{
        .target = target,
        .optimize = optimize,
    }).module("nanoui");
    // The engine is imported as Zig source, not through the C ABI: one
    // compilation unit, so search inlines into the panel.
    const core = b.createModule(.{
        .root_source_file = b.path("../core/src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "nanoui", .module = nanoui },
        .{ .name = "nanospot_core", .module = core },
    };

    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    linkSystem(app);
    const exe = b.addExecutable(.{ .name = "nanospot", .root_module = app });
    b.installArtifact(exe);

    // A bundle, so Full Disk Access has an app to list and the drag has one to carry.
    const bundle = b.addWriteFiles();
    _ = bundle.addCopyFile(exe.getEmittedBin(), "Nanospot.app/Contents/MacOS/nanospot");
    _ = bundle.addCopyFile(b.path("Info.plist"), "Nanospot.app/Contents/Info.plist");
    const icon_module = b.createModule(.{
        .root_source_file = b.path("../scripts/build_app_icon.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    for ([_][]const u8{ "CoreFoundation", "CoreGraphics", "ImageIO" }) |fw| {
        icon_module.linkFramework(fw, .{});
    }
    const icon_tool = b.addExecutable(.{ .name = "build-app-icon", .root_module = icon_module });
    const icon = b.addRunArtifact(icon_tool);
    icon.addFileArg(b.path("icon/Nanospot.png"));
    _ = bundle.addCopyFile(
        icon.addOutputFileArg("Nanospot.icns"),
        "Nanospot.app/Contents/Resources/Nanospot.icns",
    );
    const install_bundle = b.addInstallDirectory(.{
        .source_dir = bundle.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "",
    });
    // TCC keys Full Disk Access to the signature: the linker's ad-hoc one
    // names the binary, not the bundle, and binds no Info.plist.
    const identity = b.option(
        []const u8,
        "sign-identity",
        "codesign identity for the bundle (ad hoc by default)",
    ) orelse "-";
    const sign = b.addSystemCommand(&.{
        "codesign",
        "--force",
        "--sign",
        identity,
        "--identifier",
        "com.nanospot.app",
    });
    const ad_hoc_requirement_naming_bundle_not_cdhash: []const []const u8 = &.{
        "--requirements",
        "=designated => identifier \"com.nanospot.app\"",
    };
    if (std.mem.eql(u8, identity, "-")) {
        sign.addArgs(ad_hoc_requirement_naming_bundle_not_cdhash);
    }
    sign.addDirectoryArg(b.graph.path(.install_prefix, "Nanospot.app"));
    sign.step.dependOn(&install_bundle.step);
    sign.has_side_effects = true;
    b.step("bundle", "Build and sign zig-out/Nanospot.app").dependOn(&sign.step);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the panel (⌥Space shows it)").dependOn(&run.step);

    // Views render offscreen through ui.Tester: no window opens.
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    linkSystem(test_module);
    const tests = b.addTest(.{ .root_module = test_module });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);

    const bench_module = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    linkSystem(bench_module);
    const bench = b.addExecutable(.{ .name = "nanospot-bench", .root_module = bench_module });
    b.step("bench", "Run the in-process latency benchmark").dependOn(&b.addRunArtifact(bench).step);

    const screens_module = b.createModule(.{
        .root_source_file = b.path("src/screens.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    screens_module.addAnonymousImport("app_icon_png", .{
        .root_source_file = b.path("icon/Nanospot.png"),
    });
    linkSystem(screens_module);
    const screens = b.addRunArtifact(b.addExecutable(.{
        .name = "nanospot-screens",
        .root_module = screens_module,
    }));
    screens.addPassthruArgs();
    b.step("screens", "Draw every view to PNG: zig build screens -- DIR").dependOn(&screens.step);
}

/// What the app and its tests both link from macOS.
fn linkSystem(m: *std.Build.Module) void {
    for ([_][]const u8{ "Carbon", "CoreServices", "ImageIO", "Quartz", "ServiceManagement" }) |framework| {
        m.linkFramework(framework, .{});
    }
    m.linkSystemLibrary("sqlite3", .{});
}
