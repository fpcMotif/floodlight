const std = @import("std");
const presence = @import("../presence.zig");
const panel_mod = @import("../panel.zig");
const clipboard = @import("../clipboard.zig");
const t = std.testing;
const assert = std.debug.assert;

const timers_in_flight_max = 3;
const states_max = 4096;
const path_max = 64;

const Queued = enum { none, hide, show_search, paste, preview };

const ReachableState = struct {
    phase: presence.Phase = .hidden,
    summon_open: bool = false,
    timers_in_flight: u8 = 0,
    window_in: bool = false,
    alpha_one: bool = false,
    on_board: bool = false,
    queued: Queued = .none,
};

const Keys = struct { focused: bool, frame_valid: bool };

const Event = union(enum) {
    search: Keys,
    board: Keys,
    reopened_with_frame_valid: bool,
    focus_lost_with_quick_look_open: bool,
    frame_presenting: bool,
    timer,
    ask: Queued,
    settle,
};

const events = [_]Event{
    .{ .search = .{ .focused = false, .frame_valid = false } },
    .{ .search = .{ .focused = false, .frame_valid = true } },
    .{ .search = .{ .focused = true, .frame_valid = false } },
    .{ .search = .{ .focused = true, .frame_valid = true } },
    .{ .board = .{ .focused = false, .frame_valid = false } },
    .{ .board = .{ .focused = false, .frame_valid = true } },
    .{ .board = .{ .focused = true, .frame_valid = false } },
    .{ .board = .{ .focused = true, .frame_valid = true } },
    .{ .reopened_with_frame_valid = false },
    .{ .reopened_with_frame_valid = true },
    .{ .focus_lost_with_quick_look_open = false },
    .{ .focus_lost_with_quick_look_open = true },
    .{ .frame_presenting = false },
    .{ .frame_presenting = true },
    .timer,
    .{ .ask = .hide },
    .{ .ask = .show_search },
    .{ .ask = .paste },
    .{ .ask = .preview },
    .settle,
};

const GuardsExercised = struct {
    paste_delivered: bool = false,
    late_settle_dropped: bool = false,
    stale_timer_ignored: bool = false,
};

const ShellDouble = struct {
    state: ReachableState,
    frame_valid: bool = false,
    log: [16]presence.Effect = undefined,
    log_count: u8 = 0,

    fn run(ctx: ?*anyopaque, effect: presence.Effect) void {
        const shell: *ShellDouble = @ptrCast(@alignCast(ctx));
        assert(shell.log_count < shell.log.len);
        shell.log[shell.log_count] = effect;
        shell.log_count += 1;
        switch (effect) {
            .open_search => shell.state.on_board = false,
            .open_board => shell.state.on_board = true,
            .order_in_unseen => {
                shell.state.window_in = true;
                shell.state.alpha_one = false;
            },
            .order_in_seen => {
                shell.state.window_in = true;
                shell.state.alpha_one = true;
            },
            .reveal => shell.state.alpha_one = true,
            .start_entrance_timer => shell.state.timers_in_flight += 1,
            .hide_window => shell.state.window_in = false,
            .note_paste_target, .place, .order_front, .end_session, .deliver_paste => {},
        }
    }

    fn lastFrameValid(ctx: ?*anyopaque) bool {
        const shell: *ShellDouble = @ptrCast(@alignCast(ctx));
        return shell.frame_valid;
    }

    fn effects(shell: *const ShellDouble) []const presence.Effect {
        return shell.log[0..shell.log_count];
    }
};

test "every Presence state the shell can reach keeps the window, the timers, and ⌘V in step" {
    var states: [states_max]ReachableState = undefined;
    var parents: [states_max]struct { state: u16, event: u8 } = undefined;
    var guards: GuardsExercised = .{};
    states[0] = .{};
    var count: u16 = 1;
    var index: u16 = 0;
    while (index < count) : (index += 1) {
        for (events, 0..) |event, event_index| {
            const next = (step(states[index], event, &guards) catch |err| {
                printPath(&parents, index, @intCast(event_index));
                return err;
            }) orelse continue;
            if (seen(states[0..count], next)) continue;
            try t.expect(count < states_max);
            states[count] = next;
            parents[count] = .{ .state = index, .event = @intCast(event_index) };
            count += 1;
        }
    }
    try t.expect(guards.paste_delivered);
    try t.expect(guards.late_settle_dropped);
    try t.expect(guards.stale_timer_ignored);
    for ([_]presence.Phase{ .hidden, .entering, .shown }) |phase| {
        try t.expect(reached(states[0..count], phase));
    }
}

fn step(from: ReachableState, event: Event, guards: *GuardsExercised) !?ReachableState {
    var shell: ShellDouble = .{ .state = from };
    var p: presence.Presence = .{
        .phase = from.phase,
        .effects = .{ .ctx = &shell, .run = ShellDouble.run, .last_frame_valid = ShellDouble.lastFrameValid },
        .entrances = from.timers_in_flight,
        .summon_open = from.summon_open,
    };
    switch (event) {
        .search => |keys| {
            if (!summonableUnderTimerCap(from, keys.frame_valid)) return null;
            shell.frame_valid = keys.frame_valid;
            p.search(keys.focused, from.on_board);
        },
        .board => |keys| {
            if (!summonableUnderTimerCap(from, keys.frame_valid)) return null;
            shell.frame_valid = keys.frame_valid;
            p.board(keys.focused, from.on_board);
        },
        .reopened_with_frame_valid => |frame_valid| {
            if (!summonableUnderTimerCap(from, frame_valid)) return null;
            shell.frame_valid = frame_valid;
            p.reopened();
        },
        .focus_lost_with_quick_look_open => |quick_look_open| p.focusLost(quick_look_open),
        .frame_presenting => |presenting| {
            if (presenting and !from.window_in) return null;
            _ = p.framePresented(presenting);
        },
        .timer => {
            if (from.timers_in_flight == 0) return null;
            shell.state.timers_in_flight -= 1;
            p.entranceTimedOut();
            if (from.phase == .entering and p.phase == .entering) guards.stale_timer_ignored = true;
            if (from.phase == .entering and p.phase == .shown) try t.expectEqual(0, shell.state.timers_in_flight);
        },
        .ask => |queued| {
            if (!askable(from, queued)) return null;
            shell.state.queued = queued;
        },
        .settle => {
            if (from.queued == .none) return null;
            shell.state.queued = .none;
            p.settle(settleAction(from.queued));
            try expectSettled(from, shell.effects(), guards);
        },
    }
    try expectInStep(&p, &shell.state);
    return ReachableState{
        .phase = p.phase,
        .summon_open = p.summon_open,
        .timers_in_flight = shell.state.timers_in_flight,
        .window_in = shell.state.window_in,
        .alpha_one = shell.state.alpha_one,
        .on_board = shell.state.on_board,
        .queued = shell.state.queued,
    };
}

fn summonableUnderTimerCap(from: ReachableState, frame_valid: bool) bool {
    if (from.phase != .hidden) return true;
    if (frame_valid) return true;
    return from.timers_in_flight < timers_in_flight_max;
}

fn askable(from: ReachableState, queued: Queued) bool {
    assert(queued != .none);
    if (from.phase == .hidden) return false;
    if (from.queued != .none) return false;
    return switch (queued) {
        .none => unreachable,
        .hide => true,
        .show_search, .paste, .preview => from.on_board,
    };
}

fn settleAction(queued: Queued) panel_mod.Action {
    const entry: clipboard.Entry = .{ .id = 1, .kind = .text, .text = "x", .created_at = 0 };
    return switch (queued) {
        .none => unreachable,
        .hide => .hide,
        .show_search => .show_search,
        .paste => .{ .clipboard = .{ .paste = entry } },
        .preview => .{ .clipboard = .{ .preview = entry } },
    };
}

fn expectSettled(from: ReachableState, effects: []const presence.Effect, guards: *GuardsExercised) !void {
    if (from.phase == .hidden) {
        try t.expectEqualSlices(presence.Effect, &.{}, effects);
        guards.late_settle_dropped = true;
    }
    const paste_index = std.mem.indexOfScalar(presence.Effect, effects, .deliver_paste) orelse return;
    try t.expectEqual(effects.len - 1, paste_index);
    try t.expect(paste_index >= 2);
    try t.expectEqual(presence.Effect.hide_window, effects[paste_index - 2]);
    try t.expectEqual(presence.Effect.end_session, effects[paste_index - 1]);
    guards.paste_delivered = true;
}

fn expectInStep(p: *const presence.Presence, shell: *const ReachableState) !void {
    try t.expect(p.timers_fired <= p.entrances);
    try t.expectEqual(@as(u32, shell.timers_in_flight), p.entrances - p.timers_fired);
    try t.expectEqual(p.phase == .hidden, !shell.window_in);
    if (p.phase == .shown) try t.expect(shell.alpha_one);
    if (p.phase == .entering) try t.expect(!shell.alpha_one);
    if (p.phase == .entering) try t.expect(shell.timers_in_flight > 0);
    if (p.summon_open) try t.expect(p.phase != .hidden);
}

fn seen(states: []const ReachableState, state: ReachableState) bool {
    for (states) |earlier| {
        if (std.meta.eql(earlier, state)) return true;
    }
    return false;
}

fn reached(states: []const ReachableState, phase: presence.Phase) bool {
    for (states) |state| {
        if (state.phase == phase) return true;
    }
    return false;
}

fn printPath(parents: anytype, last_state: u16, last_event: u8) void {
    var path: [path_max]u8 = undefined;
    var length: usize = 0;
    path[length] = last_event;
    length += 1;
    var state = last_state;
    while (state != 0) : (state = parents[state].state) {
        assert(length < path_max);
        path[length] = parents[state].event;
        length += 1;
    }
    std.debug.print("\nshortest failing path from hidden:\n", .{});
    var position = length;
    while (position > 0) {
        position -= 1;
        std.debug.print("  {d}. {any}\n", .{ length - position, events[path[position]] });
    }
}
