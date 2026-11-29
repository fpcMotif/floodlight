//! The few syscalls the engine makes, called directly.
//!
//! `posix.system` is the raw Linux syscall table on Linux (no libc linked)
//! and libSystem on macOS. Going through it rather than `std.Io` keeps the
//! engine free of an event-loop handle it would never use: every call here is
//! one blocking syscall on a path that is already off the main thread.

const std = @import("std");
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

pub const OpenMode = enum { read, dir, create, probe };

pub fn openat(dir: fd_t, path: []const u8, mode: OpenMode) Error!fd_t {
    const flags: posix.O = switch (mode) {
        .read => .{ .CLOEXEC = true },
        // NOFOLLOW so a symlinked folder is indexed as a plain entry, never walked:
        // a link loop would otherwise recurse until max_depth.
        .dir => .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        .create => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        // NONBLOCK so a FIFO answers at once instead of waiting for a writer.
        .probe => .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true },
    };
    return posix.openat(dir, path, flags, 0o644) catch |e| mapOpenError(e);
}

pub const Kind = enum { missing, file, dir };

/// What is at `path` now, judged the way the scan judges it: a symlink is a
/// plain entry and an unreadable entry still exists.
pub fn probe(path: []const u8) Kind {
    assert(path.len > 0);
    if (openat(cwd, path, .dir)) |fd| {
        close(fd);
        return .dir;
    } else |e| if (e == error.FileNotFound) return .missing;

    if (openat(cwd, path, .probe)) |fd| {
        close(fd);
        return .file;
    } else |e| return switch (e) {
        // NotDir here means a parent is not a folder, so the path is gone.
        error.FileNotFound, error.NotDir => .missing,
        else => .file,
    };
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

pub fn monotonicNs() u64 {
    var ts: posix.timespec = std.mem.zeroes(posix.timespec);
    if (posix.errno(system.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    const sec: u64 = @intCast(@max(0, ts.sec));
    const nsec: u64 = @intCast(@max(0, ts.nsec));
    return sec *| std.time.ns_per_s +| nsec;
}

test "probe tells folders, files, symlinks, and missing paths apart" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "d");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "f", .data = "x" });
    try tmp.dir.symLink(t.io, "d", "link", .{});
    var root_buf: [posix.PATH_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(t.io, &root_buf)];
    var buf: [posix.PATH_MAX]u8 = undefined;

    const cases = [_]struct { name: []const u8, kind: Kind }{
        .{ .name = "d", .kind = .dir },
        .{ .name = "f", .kind = .file },
        .{ .name = "link", .kind = .file },
        .{ .name = "gone", .kind = .missing },
        .{ .name = "f/under-a-file", .kind = .missing },
    };
    for (cases) |c| {
        const p = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, c.name });
        try t.expectEqual(c.kind, probe(p));
    }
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
