const std = @import("std");
const assert = std.debug.assert;

pub fn runStep(io: std.Io, cwd: []const u8, argv: []const []const u8) !void {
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
