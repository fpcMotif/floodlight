const std = @import("std");
const assert = std.debug.assert;

const expected_req = "designated => identifier \"com.nanospot.app\"";
const png_signature = "\x89PNG\r\n\x1a\n";
const min_pixel_variance: f64 = 1.0;
const min_theme_luma_delta: f64 = 15.0;

const ScreenSpec = struct {
    name: []const u8,
    width: u32,
    height: u32,
    alt_height: ?u32 = null,
};

const screen_specs = [_]ScreenSpec{
    .{ .name = "search", .width = 760, .height = 560, .alt_height = 60 },
    .{ .name = "list", .width = 760, .height = 560 },
    .{ .name = "list-web", .width = 760, .height = 560 },
    .{ .name = "board", .width = 760, .height = 560 },
    .{ .name = "permission", .width = 380, .height = 110 },
    .{ .name = "permission-granted", .width = 380, .height = 110 },
    .{ .name = "settings", .width = 360, .height = 129 },
    .{ .name = "settings-approval", .width = 360, .height = 129 },
};

const PngStats = struct {
    width: u32,
    height: u32,
    mean_luma: f64,
    variance: f64,
};

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const zig_bin = if (args.len >= 2) args[1] else "zig";
    assert(zig_bin.len > 0);

    const root = try std.process.currentPathAlloc(init.io, arena);
    assert(root.len > 0);
    const app_dir = try std.fs.path.join(arena, &.{ root, "app" });
    const build_dir = try std.fs.path.join(arena, &.{ root, ".build" });
    const screens_dir = try std.fs.path.join(arena, &.{ build_dir, "screens" });

    try runStep(init.io, app_dir, &.{
        zig_bin,
        "fmt",
        "--check",
        "build.zig",
        "build.zig.zon",
        "src",
    });
    try runStep(init.io, app_dir, &.{ zig_bin, "build", "test", "--summary", "all" });
    try runStep(init.io, app_dir, &.{ zig_bin, "build", "bundle", "--release" });

    const bundle_path = try std.fs.path.join(arena, &.{ app_dir, "zig-out/Nanospot.app" });
    const bin_path = try std.fs.path.join(arena, &.{ bundle_path, "Contents/MacOS/nanospot" });
    try verifyNonEmptyFile(init.io, bin_path);
    try verifyCodesign(gpa, init.io, app_dir, bundle_path);

    try std.Io.Dir.cwd().createDirPath(init.io, build_dir);
    const snap_path = try std.fs.path.join(arena, &.{ build_dir, "nanoui-panel.png" });
    const snap_arg = try std.fmt.allocPrint(arena, "--nanoui-snapshot={s}", .{snap_path});
    try runStep(init.io, app_dir, &.{ bin_path, snap_arg, "--nanoui-script=type:cal" });
    _ = try verifyPngFile(gpa, init.io, snap_path, null);

    try std.Io.Dir.cwd().createDirPath(init.io, screens_dir);
    try runStep(init.io, app_dir, &.{ zig_bin, "build", "screens", "--", screens_dir });
    try verifyScreensSuite(gpa, init.io, screens_dir);

    try runStep(init.io, app_dir, &.{ zig_bin, "build", "bench", "--release" });
}

fn verifyScreensSuite(gpa: std.mem.Allocator, io: std.Io, screens_dir: []const u8) !void {
    assert(screens_dir.len > 0);
    for (screen_specs) |spec| {
        const light_path = try std.fmt.allocPrint(gpa, "{s}/{s}-light.png", .{ screens_dir, spec.name });
        defer gpa.free(light_path);
        const dark_path = try std.fmt.allocPrint(gpa, "{s}/{s}-dark.png", .{ screens_dir, spec.name });
        defer gpa.free(dark_path);

        const light = try verifyPngFile(gpa, io, light_path, spec);
        const dark = try verifyPngFile(gpa, io, dark_path, spec);
        try verifyThemeContrast(spec.name, light, dark);
    }
}

fn verifyThemeContrast(name: []const u8, light: PngStats, dark: PngStats) !void {
    const delta = light.mean_luma - dark.mean_luma;
    if (delta < min_theme_luma_delta) {
        std.debug.print(
            "test-nanoui: {s} light/dark luminance too close (light={d:.2}, dark={d:.2}, delta={d:.2})\n",
            .{ name, light.mean_luma, dark.mean_luma, delta },
        );
        return error.IndistinctThemeLuminance;
    }
}

fn verifyPngFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8, expected: ?ScreenSpec) !PngStats {
    assert(path.len > 0);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(32 * 1024 * 1024));
    defer gpa.free(bytes);
    return verifyPngBytes(gpa, path, bytes, expected);
}

fn verifyPngBytes(gpa: std.mem.Allocator, label: []const u8, bytes: []const u8, expected: ?ScreenSpec) !PngStats {
    const stats = decodePngStats(gpa, bytes) catch |err| {
        std.debug.print("test-nanoui: invalid PNG {s}: {s}\n", .{ label, @errorName(err) });
        return err;
    };
    if (stats.width == 0 or stats.height == 0) {
        std.debug.print("test-nanoui: zero dimensions in {s}\n", .{label});
        return error.ZeroPngDimensions;
    }
    if (expected) |spec| {
        if (!dimensionsMatch(stats.width, stats.height, spec)) {
            std.debug.print(
                "test-nanoui: {s} has dimensions {d}x{d}, expected {d}x{d} (1x or 2x)\n",
                .{ label, stats.width, stats.height, spec.width, spec.height },
            );
            return error.UnexpectedPngDimensions;
        }
    }
    if (stats.variance < min_pixel_variance) {
        std.debug.print(
            "test-nanoui: {s} appears blank (variance={d:.4}, mean_luma={d:.2})\n",
            .{ label, stats.variance, stats.mean_luma },
        );
        return error.BlankPngImage;
    }
    return stats;
}

fn dimensionsMatch(width: u32, height: u32, spec: ScreenSpec) bool {
    if (width == 0 or height == 0) return false;
    if (width % spec.width != 0) return false;
    const scale = width / spec.width;
    if (scale != 1 and scale != 2) return false;
    if (height == spec.height * scale) return true;
    if (spec.alt_height) |alt_h| {
        if (height == alt_h * scale) return true;
    }
    return false;
}

fn decodePngStats(gpa: std.mem.Allocator, bytes: []const u8) !PngStats {
    if (bytes.len < png_signature.len + 25) return error.InvalidPngSignature;
    if (!std.mem.eql(u8, bytes[0..png_signature.len], png_signature)) return error.InvalidPngSignature;

    var pos: usize = png_signature.len;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: u8 = 0;
    var saw_ihdr = false;
    var saw_iend = false;

    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);

    while (pos + 12 <= bytes.len) {
        const chunk_len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const chunk_type = bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = data_start + @as(usize, chunk_len);
        if (data_end + 4 > bytes.len) return error.TruncatedPngChunk;
        const data = bytes[data_start..data_end];
        pos = data_end + 4;

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            if (chunk_len != 13) return error.InvalidIhdr;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            bit_depth = data[8];
            color_type = data[9];
            const compression = data[10];
            const filter = data[11];
            const interlace = data[12];
            if (compression != 0 or filter != 0 or interlace != 0) return error.UnsupportedPngFormat;
            if (bit_depth != 8) return error.UnsupportedPngBitDepth;
            saw_ihdr = true;
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            saw_iend = true;
            break;
        }
    }

    if (!saw_ihdr or !saw_iend or idat.items.len == 0) return error.IncompletePng;
    if (width == 0 or height == 0) return error.ZeroPngDimensions;

    const bpp: usize = switch (color_type) {
        0 => 1, // grayscale
        2 => 3, // RGB
        4 => 2, // grayscale + alpha
        6 => 4, // RGBA
        else => return error.UnsupportedPngColorType,
    };

    const stride = @as(usize, width) * bpp;
    const expected_raw_len = @as(usize, height) * (stride + 1);
    const raw = try gpa.alloc(u8, expected_raw_len);
    defer gpa.free(raw);

    var in_reader = std.Io.Reader.fixed(idat.items);
    var window_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var dec: std.compress.flate.Decompress = .init(&in_reader, .zlib, &window_buf);
    dec.reader.readSliceAll(raw) catch return error.InvalidPngIdat;

    const prev_row = try gpa.alloc(u8, stride);
    defer gpa.free(prev_row);
    @memset(prev_row, 0);
    const cur_row = try gpa.alloc(u8, stride);
    defer gpa.free(cur_row);

    var count: f64 = 0;
    var mean: f64 = 0;
    var m2: f64 = 0;

    for (0..height) |y| {
        const row_offset = y * (stride + 1);
        const filter_type = raw[row_offset];
        const src = raw[row_offset + 1 ..][0..stride];
        try unfilterScanline(filter_type, src, prev_row, cur_row, bpp);

        var x: usize = 0;
        while (x < width) : (x += 1) {
            const px = cur_row[x * bpp ..][0..bpp];
            const luma: ?f64 = switch (color_type) {
                0 => @floatFromInt(px[0]),
                2 => rgbLuma(px[0], px[1], px[2]),
                4 => if (px[1] == 0) null else @as(f64, @floatFromInt(px[0])),
                6 => if (px[3] == 0) null else rgbLuma(px[0], px[1], px[2]),
                else => unreachable,
            };
            if (luma) |v| {
                count += 1;
                const d1 = v - mean;
                mean += d1 / count;
                const d2 = v - mean;
                m2 += d1 * d2;
            }
        }
        @memcpy(prev_row, cur_row);
    }

    if (count == 0) return error.BlankPngImage;
    return .{
        .width = width,
        .height = height,
        .mean_luma = mean,
        .variance = m2 / count,
    };
}

fn rgbLuma(r: u8, g: u8, b: u8) f64 {
    return 0.2126 * @as(f64, @floatFromInt(r)) +
        0.7152 * @as(f64, @floatFromInt(g)) +
        0.0722 * @as(f64, @floatFromInt(b));
}

fn unfilterScanline(filter_type: u8, src: []const u8, prev: []const u8, dst: []u8, bpp: usize) !void {
    switch (filter_type) {
        0 => @memcpy(dst, src),
        1 => {
            for (src, 0..) |v, i| {
                const left: u8 = if (i >= bpp) dst[i - bpp] else 0;
                dst[i] = v +% left;
            }
        },
        2 => {
            for (src, 0..) |v, i| {
                dst[i] = v +% prev[i];
            }
        },
        3 => {
            for (src, 0..) |v, i| {
                const left: u16 = if (i >= bpp) dst[i - bpp] else 0;
                const up: u16 = prev[i];
                dst[i] = v +% @as(u8, @intCast((left + up) >> 1));
            }
        },
        4 => {
            for (src, 0..) |v, i| {
                const a: i32 = if (i >= bpp) dst[i - bpp] else 0;
                const b: i32 = prev[i];
                const c: i32 = if (i >= bpp) prev[i - bpp] else 0;
                dst[i] = v +% paethPredictor(a, b, c);
            }
        },
        else => return error.InvalidPngFilter,
    }
}

fn paethPredictor(a: i32, b: i32, c: i32) u8 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return @intCast(a);
    if (pb <= pc) return @intCast(b);
    return @intCast(c);
}

fn verifyCodesign(
    gpa: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    bundle_path: []const u8,
) !void {
    assert(cwd.len > 0);
    assert(bundle_path.len > 0);
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "codesign", "-d", "-r-", bundle_path },
        .cwd = .{ .path = cwd },
        .expand_arg0 = .expand,
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    const has_in_out = std.mem.indexOf(u8, res.stdout, expected_req) != null;
    const has_in_err = std.mem.indexOf(u8, res.stderr, expected_req) != null;
    if (!res.term.success() or (!has_in_out and !has_in_err)) {
        std.debug.print(
            "test-nanoui: bundle designated requirement must name com.nanospot.app:\n{s}{s}",
            .{ res.stdout, res.stderr },
        );
        std.process.exit(1);
    }
}

fn verifyNonEmptyFile(io: std.Io, path: []const u8) !void {
    assert(path.len > 0);
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    assert(st.kind == .file);
    if (st.size == 0) return error.EmptyArtifact;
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

fn makeTestPng(gpa: std.mem.Allocator, width: u32, height: u32, pixels: []const [4]u8) ![]u8 {
    assert(pixels.len == @as(usize, width) * @as(usize, height));
    const stride = @as(usize, width) * 4;
    const raw_len = @as(usize, height) * (stride + 1);
    assert(raw_len <= 65535);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    for (0..height) |y| {
        const row = raw[y * (stride + 1) ..][0 .. stride + 1];
        row[0] = 0; // None filter
        for (0..width) |x| {
            const px = pixels[y * width + x];
            @memcpy(row[1 + x * 4 ..][0..4], &px);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, png_signature);

    var ihdr: [17]u8 = undefined;
    @memcpy(ihdr[0..4], "IHDR");
    std.mem.writeInt(u32, ihdr[4..8], width, .big);
    std.mem.writeInt(u32, ihdr[8..12], height, .big);
    ihdr[12] = 8;
    ihdr[13] = 6;
    ihdr[14] = 0;
    ihdr[15] = 0;
    ihdr[16] = 0;
    try appendChunk(gpa, &out, &ihdr);

    const idat_len = 4 + 2 + 5 + raw_len + 4;
    const idat = try gpa.alloc(u8, idat_len);
    defer gpa.free(idat);
    @memcpy(idat[0..4], "IDAT");
    idat[4] = 0x78;
    idat[5] = 0x01;
    idat[6] = 0x01;
    const len16: u16 = @intCast(raw_len);
    std.mem.writeInt(u16, idat[7..9], len16, .little);
    std.mem.writeInt(u16, idat[9..11], ~len16, .little);
    @memcpy(idat[11..][0..raw_len], raw);
    std.mem.writeInt(u32, idat[11 + raw_len ..][0..4], std.hash.Adler32.hash(raw), .big);
    try appendChunk(gpa, &out, idat);

    try appendChunk(gpa, &out, "IEND");
    return out.toOwnedSlice(gpa);
}

fn appendChunk(gpa: std.mem.Allocator, out: *std.ArrayList(u8), type_and_data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(type_and_data.len - 4), .big);
    try out.appendSlice(gpa, &len_buf);
    try out.appendSlice(gpa, type_and_data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, std.hash.Crc32.hash(type_and_data), .big);
    try out.appendSlice(gpa, &crc_buf);
}

test "PNG validation rejects bad signatures, blank images, and wrong dimensions" {
    const t = std.testing;
    try t.expectError(error.InvalidPngSignature, verifyPngBytes(t.allocator, "bad.png", "not a png at all 12345678901234567890", null));

    const blank_pixels = [_][4]u8{
        .{ 200, 200, 200, 255 },
        .{ 200, 200, 200, 255 },
        .{ 200, 200, 200, 255 },
        .{ 200, 200, 200, 255 },
    };
    const blank_png = try makeTestPng(t.allocator, 2, 2, &blank_pixels);
    defer t.allocator.free(blank_png);
    try t.expectError(error.BlankPngImage, verifyPngBytes(t.allocator, "blank.png", blank_png, null));

    const varied_light = [_][4]u8{
        .{ 240, 240, 240, 255 },
        .{ 200, 200, 200, 255 },
        .{ 235, 235, 235, 255 },
        .{ 180, 180, 180, 255 },
    };
    const light_png = try makeTestPng(t.allocator, 2, 2, &varied_light);
    defer t.allocator.free(light_png);
    const light_stats = try verifyPngBytes(t.allocator, "light.png", light_png, .{ .name = "tiny", .width = 2, .height = 2 });
    try t.expectEqual(@as(u32, 2), light_stats.width);
    try t.expectEqual(@as(u32, 2), light_stats.height);
    try t.expect(light_stats.variance >= min_pixel_variance);

    try t.expectError(
        error.UnexpectedPngDimensions,
        verifyPngBytes(t.allocator, "light.png", light_png, .{ .name = "other", .width = 10, .height = 10 }),
    );

    const varied_dark = [_][4]u8{
        .{ 25, 25, 25, 255 },
        .{ 60, 60, 60, 255 },
        .{ 30, 30, 30, 255 },
        .{ 80, 80, 80, 255 },
    };
    const dark_png = try makeTestPng(t.allocator, 2, 2, &varied_dark);
    defer t.allocator.free(dark_png);
    const dark_stats = try verifyPngBytes(t.allocator, "dark.png", dark_png, .{ .name = "tiny", .width = 2, .height = 2 });
    try verifyThemeContrast("tiny", light_stats, dark_stats);
    try t.expectError(error.IndistinctThemeLuminance, verifyThemeContrast("tiny", dark_stats, light_stats));
}

test "PNG validation decodes real light and dark repo screenshots" {
    const t = std.testing;
    const list_spec: ScreenSpec = .{ .name = "list", .width = 760, .height = 560 };
    const light = try verifyPngFile(t.allocator, t.io, "docs/src/assets/screenshots/panel-list-light.png", list_spec);
    const dark = try verifyPngFile(t.allocator, t.io, "docs/src/assets/screenshots/panel-list-dark.png", list_spec);
    try verifyThemeContrast("list", light, dark);

    const board_spec: ScreenSpec = .{ .name = "board", .width = 760, .height = 560 };
    const board_light = try verifyPngFile(t.allocator, t.io, "docs/src/assets/screenshots/panel-board-light.png", board_spec);
    const board_dark = try verifyPngFile(t.allocator, t.io, "docs/src/assets/screenshots/panel-board-dark.png", board_spec);
    try verifyThemeContrast("board", board_light, board_dark);
}
