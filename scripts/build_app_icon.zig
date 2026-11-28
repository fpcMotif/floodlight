const std = @import("std");
const assert = std.debug.assert;

const CFAllocatorRef = ?*const anyopaque;
const CFDataRef = *opaque {};
const CFMutableDataRef = *opaque {};
const CFStringRef = *opaque {};
const CGColorSpaceRef = *opaque {};
const CGContextRef = *opaque {};
const CGImageRef = *opaque {};
const CGImageSourceRef = *opaque {};
const CGImageDestinationRef = *opaque {};

const CGRect = extern struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
};

extern "c" fn CFRelease(cf: *const anyopaque) void;
extern "c" fn CFDataCreate(alloc: CFAllocatorRef, bytes: [*]const u8, len: isize) ?CFDataRef;
extern "c" fn CFDataCreateMutable(alloc: CFAllocatorRef, capacity: isize) ?CFMutableDataRef;
extern "c" fn CFDataGetBytePtr(data: CFDataRef) ?[*]const u8;
extern "c" fn CFDataGetLength(data: CFDataRef) isize;
extern "c" fn CFStringCreateWithBytes(
    alloc: CFAllocatorRef,
    bytes: [*]const u8,
    num_bytes: isize,
    encoding: u32,
    is_external: bool,
) ?CFStringRef;
extern "c" fn CGColorSpaceCreateWithName(name: CFStringRef) ?CGColorSpaceRef;
extern "c" const kCGColorSpaceSRGB: CFStringRef;
extern "c" fn CGBitmapContextCreate(
    data: ?*anyopaque,
    width: usize,
    height: usize,
    bits_per_component: usize,
    bytes_per_row: usize,
    space: CGColorSpaceRef,
    bitmap_info: u32,
) ?CGContextRef;
extern "c" fn CGContextSetInterpolationQuality(c: CGContextRef, quality: c_int) void;
extern "c" fn CGContextDrawImage(c: CGContextRef, rect: CGRect, image: CGImageRef) void;
extern "c" fn CGBitmapContextCreateImage(c: CGContextRef) ?CGImageRef;
extern "c" fn CGImageSourceCreateWithData(
    data: CFDataRef,
    options: ?*const anyopaque,
) ?CGImageSourceRef;
extern "c" fn CGImageSourceCreateImageAtIndex(
    isrc: CGImageSourceRef,
    index: usize,
    options: ?*const anyopaque,
) ?CGImageRef;
extern "c" fn CGImageDestinationCreateWithData(
    data: CFMutableDataRef,
    kind: CFStringRef,
    count: usize,
    options: ?*const anyopaque,
) ?CGImageDestinationRef;
extern "c" fn CGImageDestinationAddImage(
    idst: CGImageDestinationRef,
    image: CGImageRef,
    properties: ?*const anyopaque,
) void;
extern "c" fn CGImageDestinationFinalize(idst: CGImageDestinationRef) bool;

const utf8_encoding: u32 = 0x08000100;
const premultiplied_last: u32 = 1;
const interpolation_high: c_int = 3;

const EntrySpec = struct {
    tag: *const [4]u8,
    size_index: u8,
};

const unique_sizes = [_]u32{ 16, 32, 64, 128, 256, 512, 1024 };

const icns_entries = [_]EntrySpec{
    .{ .tag = "ic04", .size_index = 0 },
    .{ .tag = "ic11", .size_index = 1 },
    .{ .tag = "ic05", .size_index = 1 },
    .{ .tag = "ic12", .size_index = 2 },
    .{ .tag = "ic07", .size_index = 3 },
    .{ .tag = "ic13", .size_index = 4 },
    .{ .tag = "ic08", .size_index = 4 },
    .{ .tag = "ic14", .size_index = 5 },
    .{ .tag = "ic09", .size_index = 5 },
    .{ .tag = "ic10", .size_index = 6 },
};

comptime {
    assert(unique_sizes.len == 7);
    assert(icns_entries.len == 10);
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.InvalidArguments;
    const src_path = args[1];
    const out_path = args[2];
    assert(src_path.len > 0);
    assert(out_path.len > 0);

    const src_bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        src_path,
        gpa,
        .limited(32 * 1024 * 1024),
    );
    defer gpa.free(src_bytes);

    const master = try decodeSourceImage(src_bytes);
    defer CFRelease(master);

    var rendered: [unique_sizes.len][]u8 = undefined;
    var rendered_count: usize = 0;
    defer for (rendered[0..rendered_count]) |buf| gpa.free(buf);

    for (unique_sizes, 0..) |px, idx| {
        rendered[idx] = try renderPngAtSize(gpa, master, px);
        rendered_count += 1;
    }

    const icns = try packIcns(gpa, &rendered);
    defer gpa.free(icns);

    if (std.fs.path.dirname(out_path)) |parent| {
        if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(init.io, parent);
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = icns });
}

fn decodeSourceImage(src_bytes: []const u8) !CGImageRef {
    assert(src_bytes.len > 8);
    const len = std.math.cast(isize, src_bytes.len) orelse return error.IconTooLarge;
    assert(len > 0);

    const cf_data = CFDataCreate(null, src_bytes.ptr, len) orelse return error.OutOfMemory;
    defer CFRelease(cf_data);

    const source = CGImageSourceCreateWithData(cf_data, null) orelse return error.InvalidSourceIcon;
    defer CFRelease(source);

    return CGImageSourceCreateImageAtIndex(source, 0, null) orelse return error.InvalidSourceIcon;
}

fn renderPngAtSize(gpa: std.mem.Allocator, master: CGImageRef, px: u32) ![]u8 {
    assert(px >= 16);
    assert(px <= 1024);
    const side: usize = px;

    const space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB) orelse {
        return error.ColorSpaceFailed;
    };
    defer CFRelease(space);

    const ctx = CGBitmapContextCreate(
        null,
        side,
        side,
        8,
        side * 4,
        space,
        premultiplied_last,
    ) orelse return error.BitmapContextFailed;
    defer CFRelease(ctx);

    CGContextSetInterpolationQuality(ctx, interpolation_high);
    const side_f: f64 = @floatFromInt(px);
    CGContextDrawImage(ctx, .{ .x = 0, .y = 0, .w = side_f, .h = side_f }, master);

    const scaled = CGBitmapContextCreateImage(ctx) orelse return error.CreateImageFailed;
    defer CFRelease(scaled);

    return encodePng(gpa, scaled);
}

fn encodePng(gpa: std.mem.Allocator, image: CGImageRef) ![]u8 {
    const png_uti_str = "public.png";
    const png_uti = CFStringCreateWithBytes(
        null,
        png_uti_str.ptr,
        png_uti_str.len,
        utf8_encoding,
        false,
    ) orelse return error.OutOfMemory;
    defer CFRelease(png_uti);

    const mut_data = CFDataCreateMutable(null, 0) orelse return error.OutOfMemory;
    defer CFRelease(mut_data);

    const dest = CGImageDestinationCreateWithData(mut_data, png_uti, 1, null) orelse {
        return error.ImageDestinationFailed;
    };
    defer CFRelease(dest);

    CGImageDestinationAddImage(dest, image, null);
    if (!CGImageDestinationFinalize(dest)) return error.PngFinalizeFailed;

    const raw_ref: CFDataRef = @ptrCast(mut_data);
    const len_isize = CFDataGetLength(raw_ref);
    if (len_isize <= 8) return error.EmptyPng;
    const len: usize = @intCast(len_isize);
    const ptr = CFDataGetBytePtr(raw_ref) orelse return error.EmptyPng;
    const out = try gpa.dupe(u8, ptr[0..len]);
    assert(out.len == len);
    assert(std.mem.startsWith(u8, out, "\x89PNG\r\n\x1a\n"));
    return out;
}

fn packIcns(gpa: std.mem.Allocator, rendered: *const [unique_sizes.len][]u8) ![]u8 {
    var total_len: usize = 8;
    for (icns_entries) |spec| {
        const png = rendered[spec.size_index];
        assert(png.len > 8);
        total_len = try std.math.add(usize, total_len, 8 + png.len);
    }
    const total_u32 = std.math.cast(u32, total_len) orelse return error.IcnsTooLarge;
    const out = try gpa.alloc(u8, total_len);
    errdefer gpa.free(out);

    @memcpy(out[0..4], "icns");
    std.mem.writeInt(u32, out[4..8], total_u32, .big);
    var pos: usize = 8;
    for (icns_entries) |spec| {
        const png = rendered[spec.size_index];
        const chunk_len: u32 = @intCast(8 + png.len);
        @memcpy(out[pos..][0..4], spec.tag);
        std.mem.writeInt(u32, out[pos + 4 ..][0..4], chunk_len, .big);
        @memcpy(out[pos + 8 ..][0..png.len], png);
        pos += 8 + png.len;
    }
    assert(pos == total_len);
    assert(std.mem.eql(u8, out[0..4], "icns"));
    return out;
}
