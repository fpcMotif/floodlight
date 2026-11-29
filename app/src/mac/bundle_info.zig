const std = @import("std");
const assert = std.debug.assert;

const CFTypeRef = *const anyopaque;
const CFIndex = isize;
const utf8_encoding: u32 = 0x08000100;

extern "c" fn CFDataCreate(allocator: ?CFTypeRef, bytes: [*]const u8, len: CFIndex) ?CFTypeRef;
extern "c" fn CFPropertyListCreateWithData(allocator: ?CFTypeRef, data: CFTypeRef, options: usize, format: ?*CFIndex, err: ?*?CFTypeRef) ?CFTypeRef;
extern "c" fn CFStringCreateWithBytes(allocator: ?CFTypeRef, bytes: [*]const u8, len: CFIndex, encoding: u32, external: u8) ?CFTypeRef;
extern "c" fn CFStringGetCString(string: CFTypeRef, buffer: [*]u8, size: CFIndex, encoding: u32) u8;
extern "c" fn CFDictionaryGetValue(dict: CFTypeRef, key: CFTypeRef) ?CFTypeRef;
extern "c" fn CFGetTypeID(cf: CFTypeRef) usize;
extern "c" fn CFDictionaryGetTypeID() usize;
extern "c" fn CFStringGetTypeID() usize;
extern "c" fn CFRelease(cf: CFTypeRef) void;

pub const max_name_bytes = 256;
pub const max_plist_bytes = 1 << 20;

pub const Name = struct {
    buf: [max_name_bytes]u8 = undefined,
    len: usize = 0,

    pub fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

pub const Info = struct {
    display_name: Name = .{},
    bundle_name: Name = .{},
    bundle_id: Name = .{},
};

pub fn parse(bytes: []const u8) Info {
    var info: Info = .{};
    if (bytes.len == 0 or bytes.len > max_plist_bytes) return info;
    const data = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return info;
    defer CFRelease(data);
    const plist = CFPropertyListCreateWithData(null, data, 0, null, null) orelse return info;
    defer CFRelease(plist);
    if (CFGetTypeID(plist) != CFDictionaryGetTypeID()) return info;
    readString(plist, "CFBundleDisplayName", &info.display_name);
    readString(plist, "CFBundleName", &info.bundle_name);
    readString(plist, "CFBundleIdentifier", &info.bundle_id);
    assert(info.display_name.len < max_name_bytes and info.bundle_name.len < max_name_bytes);
    assert(info.bundle_id.len < max_name_bytes);
    return info;
}

fn readString(dict: CFTypeRef, key: []const u8, out: *Name) void {
    assert(key.len > 0);
    const cf_key = CFStringCreateWithBytes(null, key.ptr, @intCast(key.len), utf8_encoding, 0) orelse return;
    defer CFRelease(cf_key);
    const value = CFDictionaryGetValue(dict, cf_key) orelse return;
    if (CFGetTypeID(value) != CFStringGetTypeID()) return;
    if (CFStringGetCString(value, &out.buf, out.buf.len, utf8_encoding) == 0) return;
    const raw = std.mem.sliceTo(&out.buf, 0);
    assert(raw.len < out.buf.len);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    std.mem.copyForwards(u8, out.buf[0..trimmed.len], trimmed);
    out.len = trimmed.len;
    assert(out.len <= raw.len);
}
