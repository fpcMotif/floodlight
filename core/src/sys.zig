//! The few syscalls the engine makes, called directly.
//!
//! `posix.system` is the raw Linux syscall table on Linux (no libc linked)
//! and libSystem on macOS. Going through it rather than `std.Io` keeps the
//! engine free of an event-loop handle it would never use: every call here is
//! one blocking syscall on a path that is already off the main thread.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const system = posix.system;
const assert = std.debug.assert;

pub const fd_t = posix.fd_t;
pub const cwd: fd_t = posix.AT.FDCWD;
const max_eintr_retries: u32 = 64;
const max_write_spins: u32 = 1_048_576;

pub const Error = error{
    FileNotFound,
    AccessDenied,
    NotDir,
    IsDir,
    PathAlreadyExists,
    NoSpaceLeft,
    NameTooLong,
    OutOfMemory,
    Unexpected,
};

fn fail(e: posix.E) Error {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .EXIST => error.PathAlreadyExists,
        .NOSPC, .DQUOT => error.NoSpaceLeft,
        .NAMETOOLONG => error.NameTooLong,
        else => error.Unexpected,
    };
}

fn zpath(path: []const u8, buf: *[posix.PATH_MAX:0]u8) Error![*:0]const u8 {
    assert(buf.len == posix.PATH_MAX);
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    assert(buf[path.len] == 0);
    return buf;
}

pub const OpenMode = enum { read, dir, create };

pub fn openat(dir: fd_t, path: []const u8, mode: OpenMode) Error!fd_t {
    const flags: posix.O = switch (mode) {
        .read => .{ .CLOEXEC = true },
        // NOFOLLOW so a symlinked folder is indexed as a plain entry, never walked:
        // a link loop would otherwise recurse until max_depth.
        .dir => .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        // EXCL and NOFOLLOW so a temporary write cannot follow or clobber an existing entry.
        .create => .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        },
    };
    const perm: posix.mode_t = if (mode == .create) 0o600 else 0;
    return posix.openat(dir, path, flags, perm) catch |e| mapOpenError(e);
}

/// Opens the root of a scan, which unlike its children may be a symlink
/// (`/tmp` on macOS is one).
pub fn openRoot(path: []const u8) Error!fd_t {
    const flags: posix.O = .{ .DIRECTORY = true, .CLOEXEC = true };
    return posix.openat(cwd, path, flags, 0) catch |e| mapOpenError(e);
}

fn mapOpenError(e: posix.OpenError) Error {
    return switch (e) {
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.NotDir => error.NotDir,
        error.IsDir => error.IsDir,
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.NameTooLong => error.NameTooLong,
        error.NoSpaceLeft => error.NoSpaceLeft,
        else => error.Unexpected,
    };
}

pub fn close(fd: fd_t) void {
    _ = system.close(fd);
}

pub fn pwriteAll(fd: fd_t, bytes: []const u8, offset: u64) Error!void {
    assert(fd != -1);
    var done: usize = 0;
    var spins: u32 = 0;
    while (done < bytes.len) : (spins += 1) {
        if (spins >= max_write_spins) return error.Unexpected;
        const pos = std.math.add(u64, offset, done) catch return error.Unexpected;
        const off_t = std.math.cast(posix.off_t, pos) orelse return error.Unexpected;
        const rc = system.pwrite(fd, bytes.ptr + done, bytes.len - done, off_t);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const wrote = std.math.cast(usize, rc) orelse return error.Unexpected;
                if (wrote == 0) return error.Unexpected;
                done += wrote;
            },
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
    assert(done == bytes.len);
}

pub fn ftruncate(fd: fd_t, len: u64) Error!void {
    assert(fd != -1);
    const off_t = std.math.cast(posix.off_t, len) orelse return error.Unexpected;
    for (0..max_eintr_retries) |_| {
        switch (posix.errno(system.ftruncate(fd, off_t))) {
            .SUCCESS => return,
            .INTR => continue,
            else => |e| return fail(e),
        }
    }
    return error.Unexpected;
}

pub fn size(fd: fd_t) Error!u64 {
    const rc = system.lseek(fd, 0, posix.SEEK.END);
    return switch (posix.errno(rc)) {
        .SUCCESS => std.math.cast(u64, rc) orelse error.Unexpected,
        else => |e| fail(e),
    };
}

pub fn renameat(dir: fd_t, old: []const u8, new: []const u8) Error!void {
    var a: [posix.PATH_MAX:0]u8 = undefined;
    var b: [posix.PATH_MAX:0]u8 = undefined;
    switch (posix.errno(system.renameat(dir, try zpath(old, &a), dir, try zpath(new, &b)))) {
        .SUCCESS => {},
        else => |e| return fail(e),
    }
}

pub fn unlinkat(dir: fd_t, path: []const u8) void {
    var a: [posix.PATH_MAX:0]u8 = undefined;
    _ = system.unlinkat(dir, zpath(path, &a) catch return, 0);
}

pub fn mmapRead(fd: fd_t, len: usize) Error![]align(std.heap.page_size_min) const u8 {
    return posix.mmap(
        null,
        len,
        .{ .READ = true },
        .{ .TYPE = .PRIVATE },
        fd,
        0,
    ) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        else => error.Unexpected,
    };
}

pub fn munmap(bytes: []align(std.heap.page_size_min) const u8) void {
    posix.munmap(bytes);
}

pub fn pid() i32 {
    return @intCast(system.getpid());
}

pub fn fillRandom(buf: []u8) Error!void {
    assert(buf.len > 0);
    if (builtin.link_libc and @TypeOf(system.arc4random_buf) != void) {
        system.arc4random_buf(buf.ptr, buf.len);
        return;
    }
    if (@TypeOf(system.getrandom) != void) {
        var done: usize = 0;
        var spins: u32 = 0;
        while (done < buf.len) : (spins += 1) {
            if (spins >= max_eintr_retries) return error.Unexpected;
            const rc = system.getrandom(buf.ptr + done, buf.len - done, 0);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const got = std.math.cast(usize, rc) orelse return error.Unexpected;
                    if (got == 0) return error.Unexpected;
                    done += got;
                },
                .INTR => continue,
                else => |e| return fail(e),
            }
        }
        assert(done == buf.len);
        return;
    }
    @compileError("no OS random source available for this target");
}

pub fn monotonicNs() u64 {
    var ts: posix.timespec = std.mem.zeroes(posix.timespec);
    if (posix.errno(system.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    const sec: u64 = @intCast(@max(0, ts.sec));
    const nsec: u64 = @intCast(@max(0, ts.nsec));
    return sec *| std.time.ns_per_s +| nsec;
}

test "a mapping larger than the address space reports OutOfMemory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(t.io, .{ .sub_path = "f", .data = "x" });

    const fd = try openat(tmp.dir.handle, "f", .read);
    defer close(fd);

    try t.expectError(error.OutOfMemory, mmapRead(fd, @divFloor(std.math.maxInt(usize), 2)));
}

test "openat create rejects existing files and symlinks and uses 0o600 permissions" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();

    const fd = try openat(tmp.dir.handle, "fresh", .create);
    close(fd);
    const st = try tmp.dir.statFile(t.io, "fresh", .{});
    try t.expectEqual(@as(posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    // Existing regular file must be rejected.
    try t.expectError(error.PathAlreadyExists, openat(tmp.dir.handle, "fresh", .create));

    // Existing symlink to a target must be rejected without clobbering the target.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "target", .data = "keep" });
    try tmp.dir.symLink(t.io, "target", "link", .{});
    if (openat(tmp.dir.handle, "link", .create)) |unexpected_fd| {
        close(unexpected_fd);
        return error.TestUnexpectedResult;
    } else |err| {
        try t.expect(err == error.PathAlreadyExists or err == error.Unexpected);
    }
    var target_buf: [16]u8 = undefined;
    const target_data = try tmp.dir.readFile(t.io, "target", &target_buf);
    try t.expectEqualStrings("keep", target_data);

    // Dangling symlink must also be rejected.
    try tmp.dir.symLink(t.io, "missing-target", "dangling", .{});
    if (openat(tmp.dir.handle, "dangling", .create)) |unexpected_fd| {
        close(unexpected_fd);
        return error.TestUnexpectedResult;
    } else |err| {
        try t.expect(err == error.PathAlreadyExists or err == error.Unexpected);
    }
}
