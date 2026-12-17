//! A filtered, selectable list of rows: the search panel's results and the
//! clipboard board's history. The caller fetches rows; the list owns the
//! memory behind them, the filter, the selection, and when to ask again.
const std = @import("std");

/// `Filter` must have an `.all` value and `includes(Filter, Item) bool`.
/// `keyOf` names an item across fetches; it must not point into the rows,
/// since a new fetch frees them.
pub fn List(comptime Item: type, comptime Filter: type, comptime Key: type, comptime keyOf: fn (Item) Key) type {
    return struct {
        const Self = @This();

        arena: std.heap.ArenaAllocator,
        rows: []Item = &.{},
        visible: []Item = &.{},
        counts: std.enums.EnumArray(Filter, usize) = .initFill(0),
        filter: Filter = .all,
        selected: usize = 0,
        /// The selection moved or the rows changed: scroll it into view.
        reveal: bool = false,
        /// The rows' source changed under an unchanged query.
        stale: bool = false,
        /// The last fetch failed: no rows, whatever the query matches.
        failed: bool = false,
        /// The query `rows` answers, kept outside the arena.
        query: std.ArrayList(u8) = .empty,
        /// The selection to find again after a stale refresh.
        kept: ?Key = null,

        pub fn init(gpa: std.mem.Allocator) Self {
            return .{ .arena = .init(gpa) };
        }

        pub fn deinit(l: *Self) void {
            l.query.deinit(l.arena.child_allocator);
            l.arena.deinit();
        }

        /// Forgets the rows, the query, the filter, and the memory behind them.
        pub fn reset(l: *Self) void {
            l.rows = &.{};
            l.visible = &.{};
            l.counts = .initFill(0);
            l.query.clearRetainingCapacity();
            l.filter = .all;
            l.selected = 0;
            l.reveal = false;
            l.stale = false;
            l.failed = false;
            l.kept = null;
            _ = l.arena.reset(.free_all);
        }

        pub fn needsQuery(l: *const Self, query: []const u8) bool {
            return l.stale or !std.mem.eql(u8, query, l.query.items);
        }

        pub fn markStale(l: *Self) void {
            l.stale = true;
        }

        pub fn answered(l: *const Self) []const u8 {
            return l.query.items;
        }

        /// Frees the previous rows; fetch the new ones with the allocator
        /// returned, then hand them to `setRows`, or call `fail`.
        pub fn beginQuery(l: *Self, query: []const u8) std.mem.Allocator {
            const same = l.stale and std.mem.eql(u8, query, l.query.items);
            l.kept = if (same) if (l.selection()) |x| keyOf(x) else null else null;
            _ = l.arena.reset(.retain_capacity);
            l.rows = &.{};
            l.visible = &.{};
            l.counts = .initFill(0);
            return l.arena.allocator();
        }

        /// On error nothing is answered: the next refresh asks again.
        pub fn setRows(l: *Self, query: []const u8, rows: []Item) !void {
            if (!std.mem.eql(u8, query, l.query.items)) {
                try l.query.ensureTotalCapacity(l.arena.child_allocator, query.len);
                l.query.clearRetainingCapacity();
                l.query.appendSliceAssumeCapacity(query);
            }
            l.rows = rows;
            l.stale = false;
            l.failed = false;
            l.recomputeCounts();
            l.applyFilter();
            const key = l.kept orelse return;
            l.kept = null;
            for (l.visible, 0..) |x, i| if (std.meta.eql(keyOf(x), key)) {
                l.selected = i;
                return;
            };
        }

        /// Rows for the query already answered, allocated from `allocator()`:
        /// more arrived late. The selection keeps its row, or its place when
        /// that row is gone.
        pub fn replaceRows(l: *Self, rows: []Item) void {
            const at = l.selected;
            const key: ?Key = if (at < l.visible.len) keyOf(l.visible[at]) else null;
            const reveal = l.reveal;
            l.rows = rows;
            l.recomputeCounts();
            l.applyFilter();
            if (l.visible.len > 0) l.selected = @min(at, l.visible.len - 1);
            if (key) |k| for (l.visible, 0..) |x, i| if (std.meta.eql(keyOf(x), k)) {
                l.selected = i;
                break;
            };
            l.reveal = reveal;
        }

        /// What the current rows live in, until the next `beginQuery`.
        pub fn allocator(l: *Self) std.mem.Allocator {
            return l.arena.allocator();
        }

        /// After a failed fetch: no rows, and the next refresh asks again.
        pub fn fail(l: *Self) void {
            l.rows = &.{};
            l.visible = &.{};
            l.counts = .initFill(0);
            l.selected = 0;
            l.kept = null;
            l.failed = true;
        }

        pub fn count(l: *const Self, f: Filter) usize {
            return l.counts.get(f);
        }

        pub fn selectFilter(l: *Self, f: Filter) void {
            l.filter = f;
            l.applyFilter();
        }

        fn recomputeCounts(l: *Self) void {
            l.counts = .initFill(0);
            l.counts.set(.all, l.rows.len);
            const filters = comptime std.enums.values(Filter);
            for (l.rows) |x| {
                inline for (filters) |f| {
                    if (f != .all and f.includes(x)) {
                        l.counts.getPtr(f).* += 1;
                    }
                }
            }
        }

        fn applyFilter(l: *Self) void {
            if (l.filter == .all) {
                l.visible = l.rows;
                l.selected = 0;
                l.reveal = true;
                return;
            }
            const wanted = l.counts.get(l.filter);
            if (wanted == 0) {
                l.visible = &.{};
                l.selected = 0;
                l.reveal = true;
                return;
            }
            const out = l.arena.allocator().alloc(Item, wanted) catch {
                l.visible = &.{};
                l.selected = 0;
                l.failed = true;
                return;
            };
            var n: usize = 0;
            for (l.rows) |x| if (l.filter.includes(x)) {
                out[n] = x;
                n += 1;
            };
            std.debug.assert(n == wanted);
            l.visible = out[0..n];
            l.selected = 0;
            l.reveal = true;
        }

        pub fn move(l: *Self, down: bool) void {
            if (l.visible.len == 0) return;
            l.selected = if (down) @min(l.selected + 1, l.visible.len - 1) else l.selected -| 1;
            l.reveal = true;
        }

        pub fn selection(l: *const Self) ?Item {
            return if (l.selected < l.visible.len) l.visible[l.selected] else null;
        }

        /// Selects row `at`, or the last row when fewer remain.
        pub fn clampSelection(l: *Self, at: usize) void {
            if (l.visible.len > 0) l.selected = @min(at, l.visible.len - 1);
            l.reveal = true;
        }

        /// The scroll offset that brings the selection into a view `view_h`
        /// tall scrolled to `now`, once per reveal; null when it already shows.
        pub fn takeScroll(l: *Self, vp: ScrollViewport) ?f32 {
            if (!l.reveal) return null;
            l.reveal = false;
            std.debug.assert(vp.row_h > 0);
            std.debug.assert(vp.view_h >= 0);
            const top = @as(f32, @floatFromInt(l.selected)) * vp.row_h;
            if (top < vp.now) return top;
            if (top + vp.row_h > vp.now + vp.view_h) return top + vp.row_h - vp.view_h;
            return null;
        }
    };
}

pub const ScrollViewport = struct {
    now: f32,
    view_h: f32,
    row_h: f32,
};

pub const Viewport = struct {
    offset: f32,
    len: usize,
    row_h: f32,
    view_h: f32,
    margin: usize,
};

pub const RowRange = struct { first: usize, end: usize };

/// The rows a view `view_h` tall scrolled to `offset` shows, with `margin`
/// rows either side so an overscroll never reveals a gap.
pub fn rowsInView(vp: Viewport) RowRange {
    if (vp.len == 0 or !(vp.row_h > 0)) return .{ .first = 0, .end = 0 };
    const top_f = if (std.math.isFinite(vp.offset)) @max(0, @floor(vp.offset / vp.row_h)) else 0;
    const len_f: f32 = @floatFromInt(vp.len);
    const top_row: usize = if (top_f >= len_f) vp.len else @intFromFloat(top_f);
    const view_f = if (std.math.isFinite(vp.view_h)) @max(0, @ceil(vp.view_h / vp.row_h)) else len_f;
    const in_view: usize = if (view_f >= len_f) vp.len else @intFromFloat(view_f);
    const range: RowRange = .{
        .first = @min(vp.len, top_row -| vp.margin),
        .end = @min(vp.len, top_row +| in_view +| vp.margin),
    };
    std.debug.assert(range.first <= range.end);
    std.debug.assert(range.end <= vp.len);
    return range;
}
