//! Lightweight Zig relative date formatting with cached local day boundaries
//! and zero Objective-C or autorelease pool overhead.
const std = @import("std");
const assert = std.debug.assert;

const Tm = extern struct {
    tm_sec: c_int = 0,
    tm_min: c_int = 0,
    tm_hour: c_int = 0,
    tm_mday: c_int = 0,
    tm_mon: c_int = 0,
    tm_year: c_int = 0,
    tm_wday: c_int = 0,
    tm_yday: c_int = 0,
    tm_isdst: c_int = 0,
    tm_gmtoff: c_long = 0,
    tm_zone: ?[*:0]const u8 = null,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *Tm) ?*Tm;
extern "c" fn mktime(tm: *Tm) std.c.time_t;
extern "c" fn time(tloc: ?*std.c.time_t) std.c.time_t;

const weekdays = [_][]const u8{
    "Sunday",
    "Monday",
    "Tuesday",
    "Wednesday",
    "Thursday",
    "Friday",
    "Saturday",
};

const months = [_][]const u8{
    "Jan",
    "Feb",
    "Mar",
    "Apr",
    "May",
    "Jun",
    "Jul",
    "Aug",
    "Sep",
    "Oct",
    "Nov",
    "Dec",
};

const DayBounds = struct {
    valid: bool = false,
    today_start: i64 = 0,
    tomorrow_start: i64 = 0,
    yesterday_start: i64 = 0,
    week_start: i64 = 0,
};

threadlocal var cached_bounds: DayBounds = .{};

fn localTm(secs: i64) ?Tm {
    const t_val = std.math.cast(std.c.time_t, secs) orelse return null;
    var out: Tm = .{};
    _ = localtime_r(&t_val, &out) orelse return null;
    return out;
}

fn dayStartOffset(base: Tm, delta_days: c_int) ?i64 {
    var tm = base;
    tm.tm_hour = 0;
    tm.tm_min = 0;
    tm.tm_sec = 0;
    tm.tm_mday += delta_days;
    tm.tm_isdst = -1;
    const res = mktime(&tm);
    if (res == -1) return null;
    return @intCast(res);
}

fn boundsFor(now_sec: i64) ?DayBounds {
    if (cached_bounds.valid and now_sec >= cached_bounds.today_start and now_sec < cached_bounds.tomorrow_start) {
        return cached_bounds;
    }
    const now_tm = localTm(now_sec) orelse return null;
    const today_start = dayStartOffset(now_tm, 0) orelse return null;
    const tomorrow_start = dayStartOffset(now_tm, 1) orelse return null;
    const yesterday_start = dayStartOffset(now_tm, -1) orelse return null;
    const week_start = dayStartOffset(now_tm, -6) orelse return null;
    assert(today_start < tomorrow_start);
    assert(week_start < yesterday_start and yesterday_start < today_start);
    cached_bounds = .{
        .valid = true,
        .today_start = today_start,
        .tomorrow_start = tomorrow_start,
        .yesterday_start = yesterday_start,
        .week_start = week_start,
    };
    return cached_bounds;
}

fn formatTime12(hour24: u32, minute: u32) struct { hour: u32, min: u32, meridiem: []const u8 } {
    assert(hour24 < 24);
    assert(minute < 60);
    const pm = hour24 >= 12;
    const h = switch (hour24 % 12) {
        0 => 12,
        else => |v| v,
    };
    return .{ .hour = h, .min = minute, .meridiem = if (pm) "PM" else "AM" };
}

/// Formats `secs` (Unix epoch seconds) relative to the current local wall clock:
/// "Today at 3:03 PM", "Yesterday", "Monday at 3:03 PM", or "Jan 5, 2026".
pub fn relativeDate(secs: i64, arena: std.mem.Allocator) []const u8 {
    return relativeDateAt(secs, @intCast(time(null)), arena);
}

/// Formats `secs` relative to `now_sec` using cached local day boundaries.
pub fn relativeDateAt(secs: i64, now_sec: i64, arena: std.mem.Allocator) []const u8 {
    if (boundsFor(now_sec)) |bounds| {
        if (secs >= bounds.today_start and secs < bounds.tomorrow_start) {
            // Fast path on non-DST days: zero C calls.
            if (bounds.tomorrow_start - bounds.today_start == 86400) {
                const sod: u64 = @intCast(secs - bounds.today_start);
                const t12 = formatTime12(@intCast(sod / 3600), @intCast((sod % 3600) / 60));
                return std.fmt.allocPrint(arena, "Today at {d}:{d:0>2} {s}", .{ t12.hour, t12.min, t12.meridiem }) catch "";
            }
            const tm = localTm(secs) orelse return "";
            const t12 = formatTime12(@intCast(tm.tm_hour), @intCast(tm.tm_min));
            return std.fmt.allocPrint(arena, "Today at {d}:{d:0>2} {s}", .{ t12.hour, t12.min, t12.meridiem }) catch "";
        }
        if (secs >= bounds.yesterday_start and secs < bounds.today_start) {
            return "Yesterday";
        }
        if (secs >= bounds.week_start and secs < bounds.yesterday_start) {
            const tm = localTm(secs) orelse return "";
            const wday: usize = if (tm.tm_wday >= 0 and tm.tm_wday < 7) @intCast(tm.tm_wday) else 0;
            const t12 = formatTime12(@intCast(tm.tm_hour), @intCast(tm.tm_min));
            return std.fmt.allocPrint(arena, "{s} at {d}:{d:0>2} {s}", .{ weekdays[wday], t12.hour, t12.min, t12.meridiem }) catch "";
        }
    }
    const tm = localTm(secs) orelse return "";
    const mon: usize = if (tm.tm_mon >= 0 and tm.tm_mon < 12) @intCast(tm.tm_mon) else 0;
    const year: i64 = @as(i64, tm.tm_year) + 1900;
    return std.fmt.allocPrint(arena, "{s} {d}, {d}", .{ months[mon], tm.tm_mday, year }) catch "";
}

const t = std.testing;

test "relativeDateAt formats today, yesterday, within week, and older dates" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Pick a stable noon timestamp in local time (2026-06-15 12:00:00 local).
    var noon_tm: Tm = .{
        .tm_year = 2026 - 1900,
        .tm_mon = 5, // June
        .tm_mday = 15,
        .tm_hour = 12,
        .tm_min = 0,
        .tm_sec = 0,
        .tm_isdst = -1,
    };
    const now_sec: i64 = @intCast(mktime(&noon_tm));
    const bounds = boundsFor(now_sec).?;

    // Today midnight -> 12:00 AM
    try t.expectEqualStrings("Today at 12:00 AM", relativeDateAt(bounds.today_start, now_sec, a));
    // Today 9:41 AM
    try t.expectEqualStrings("Today at 9:41 AM", relativeDateAt(bounds.today_start + 9 * 3600 + 41 * 60, now_sec, a));
    // Today 12:05 PM
    try t.expectEqualStrings("Today at 12:05 PM", relativeDateAt(bounds.today_start + 12 * 3600 + 5 * 60, now_sec, a));
    // Today 3:03 PM
    try t.expectEqualStrings("Today at 3:03 PM", relativeDateAt(bounds.today_start + 15 * 3600 + 3 * 60, now_sec, a));

    // Yesterday -> constant string with no allocation
    try t.expectEqualStrings("Yesterday", relativeDateAt(bounds.yesterday_start + 3600, now_sec, a));

    // 3 days ago (2026-06-15 is Monday, 3 days earlier is Friday)
    var fri_tm = noon_tm;
    fri_tm.tm_mday -= 3;
    fri_tm.tm_hour = 14;
    fri_tm.tm_min = 7;
    fri_tm.tm_isdst = -1;
    const fri_sec: i64 = @intCast(mktime(&fri_tm));
    try t.expectEqualStrings("Friday at 2:07 PM", relativeDateAt(fri_sec, now_sec, a));

    // 10 days ago (2026-06-05) -> "Jun 5, 2026"
    var old_tm = noon_tm;
    old_tm.tm_mday -= 10;
    old_tm.tm_isdst = -1;
    const old_sec: i64 = @intCast(mktime(&old_tm));
    try t.expectEqualStrings("Jun 5, 2026", relativeDateAt(old_sec, now_sec, a));
}
