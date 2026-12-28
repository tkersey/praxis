const std = @import("std");
const Timing = enum { sealed, early, late };
const Schedule = enum { a_first, b_first, parked, restored };
const Event = enum { park_a, park_b, wait_b, restore, x0, x1, tell0, tell1, y0, y1 };
const Trace = struct { world: u2, schedule: Schedule, events: []const Event };
const Accepted = struct { index: u8, traces: []const Trace };

const Recipient = struct {
    y: ?u1 = null,
    told: ?u1 = null,

    fn take(self: Recipient, table: u4, b: u1, timing: Timing) Event {
        if (self.y) |prior| return if (prior == 1) .y1 else .y0;
        const view: u2 = if (timing == .early)
            2 * @as(u2, b) + (self.told orelse return .wait_b)
        else
            b;
        return if ((table >> view) & 1 == 1) .y1 else .y0;
    }
};

const Round = struct {
    x: ?u1 = null,
    right: Recipient = .{},

    fn observe(self: *Round, event: Event) void {
        switch (event) {
            .x0, .x1 => self.x = @intFromBool(event == .x1),
            .y0, .y1 => self.right.y = @intFromBool(event == .y1),
            .tell0, .tell1 => self.right.told = @intFromBool(event == .tell1),
            else => {},
        }
    }
};

const Log = struct {
    allocator: std.mem.Allocator,
    state: Round = .{},
    events: std.ArrayList(Event) = .empty,

    fn post(self: *Log, event: Event) !void {
        try self.events.append(self.allocator, event);
        self.state.observe(event);
    }

    fn restore(self: *Log) !void {
        const saved = self.state;
        self.state = .{};
        for (self.events.items) |event| self.state.observe(event);
        if (!std.meta.eql(saved, self.state)) return error.LostCommitment;
        try self.post(.restore);
    }
};

fn play(alloc: std.mem.Allocator, index: u8, world: u2, timing: Timing, schedule: Schedule) !Trace {
    const a: u1 = @intCast(world / 2);
    const b: u1 = @truncate(world);
    const left: u2 = @truncate(index);
    const right: u4 = @intCast(index >> 2);
    var log = Log{ .allocator = alloc };
    if (schedule == .parked or schedule == .restored) {
        try log.post(.park_a);
        try log.post(.park_b);
    }
    if (schedule == .restored) try log.restore();
    if (schedule == .b_first or schedule == .restored)
        try log.post(log.state.right.take(right, b, timing));
    try log.post(if ((left >> a) & 1 == 1) .x1 else .x0);
    if (schedule == .restored) try log.restore();
    const disclosure: Event = if (log.state.x.? == 1) .tell1 else .tell0;
    if (timing == .early) try log.post(disclosure);
    if (log.state.right.y == null) try log.post(log.state.right.take(right, b, timing));
    if (timing == .late) try log.post(disclosure);
    if (schedule == .restored) try log.restore();
    const replay = log.state.right.take(right, b, timing);
    if (replay != (if (log.state.right.y.? == 1) Event.y1 else Event.y0))
        return error.LostCommitment;
    return .{ .world = world, .schedule = schedule, .events = log.events.items };
}

fn check(index: u8, timing: Timing, trace: Trace) !bool {
    const a = trace.world >> 1;
    const b = trace.world & 1;
    const x = (index >> a) & 1;
    const key = if (timing == .early) 2 + 2 * @as(u8, b) + x else 2 + @as(u8, b);
    const y = (index >> @intCast(key)) & 1;
    const first: Event = if (x == 1) .x1 else .x0;
    const second: Event = if (y == 1) .y1 else .y0;
    const tell: Event = if (x == 1) .tell1 else .tell0;
    const opening: []const Event = switch (trace.schedule) {
        .a_first, .b_first => &.{},
        .parked => &.{ .park_a, .park_b },
        .restored => &.{ .park_a, .park_b, .restore },
    };
    if (!std.mem.startsWith(Event, trace.events, opening)) return error.InvalidTrace;
    const moves = trace.events[opening.len..];
    const expected: []const Event = switch (trace.schedule) {
        .a_first, .parked => switch (timing) {
            .sealed => &.{ first, second },
            .early => &.{ first, tell, second },
            .late => &.{ first, second, tell },
        },
        .b_first => switch (timing) {
            .sealed => &.{ second, first },
            .early => &.{ .wait_b, first, tell, second },
            .late => &.{ second, first, tell },
        },
        .restored => switch (timing) {
            .sealed => &.{ second, first, .restore, .restore },
            .early => &.{ .wait_b, first, .restore, tell, second, .restore },
            .late => &.{ second, first, .restore, tell, .restore },
        },
    };
    if (!std.mem.eql(Event, moves, expected)) return error.InvalidTrace;
    return x ^ y == a & b;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.InvalidArguments;
    const worlds = try std.fmt.parseInt(u4, args[1], 10);
    if (worlds == 0) return error.EmptyDomain;
    const timing = std.meta.stringToEnum(Timing, args[2]) orelse return error.InvalidArguments;
    const size: u8 = if (timing == .early) 64 else 16;
    var accepted: std.ArrayList(Accepted) = .empty;
    for (0..size) |i| {
        const index: u8 = @intCast(i);
        var traces: std.ArrayList(Trace) = .empty;
        var wins = true;
        for (0..4) |j| {
            const world: u2 = @intCast(j);
            if ((worlds >> world) & 1 == 0) continue;
            for (std.enums.values(Schedule)) |schedule| {
                const trace = try play(arena, index, world, timing, schedule);
                if (!try check(index, timing, trace)) wins = false;
                try traces.append(arena, trace);
            }
        }
        if (wins) try accepted.append(arena, .{ .index = index, .traces = traces.items });
    }
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .size = size,
        .accepted = accepted.items,
    }, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
}

test "disclosure before commitment and a changed local choice cannot pass as a sealed win" {
    var trace = Trace{ .world = 0, .schedule = .a_first, .events = &.{ .x0, .y0 } };
    try std.testing.expect(try check(0, .sealed, trace));
    trace.events = &.{ .x0, .tell0, .y0 };
    try std.testing.expectError(error.InvalidTrace, check(0, .sealed, trace));
    try std.testing.expectError(error.InvalidTrace, check(0, .late, trace));
    try std.testing.expect(try check(0, .early, trace));
    trace.events = &.{ .x1, .y1 };
    try std.testing.expectError(error.InvalidTrace, check(0, .sealed, trace));
}
