const std = @import("std");
const Run = @import("detached.zig");

const Timing = enum { sealed, early, late };
const Schedule = enum { a_first, b_first, parked, restored };
const Event = enum { park_a, park_b, wait_b, restore, x0, x1, tell0, tell1, y0, y1 };
const Trace = struct { world: u2, schedule: Schedule, events: []const Event };
const Record = struct { index: u8, traces: []const Trace };
const Plan = struct { trusted: []const u8, image: []const u8 };
const Pair = struct { index: u8, a: Plan, b: Plan };

const Actor = struct {
    child: std.process.Child,
    io: std.Io,

    fn start(r: *const Run, plan: Plan) !Actor {
        const child = try std.process.spawn(r.io, .{
            .argv = &.{ r.args[2], plan.trusted, plan.image },
            .cwd = .{ .dir = r.cwd },
            .stdin = .pipe,
            .stdout = .pipe,
        });
        return .{ .child = child, .io = r.io };
    }

    fn ask(self: *Actor, command: u8) !u8 {
        try self.child.stdin.?.writeStreamingAll(self.io, &.{'0' + command});
        var bytes: [2]u8 = undefined;
        const n = try self.child.stdout.?.readStreaming(self.io, &.{&bytes});
        if (n != 1 or bytes[0] < '0' or bytes[0] > '4') return error.InvalidLocalResponse;
        return bytes[0] - '0';
    }

    fn send(self: *Actor, command: u8, expected: u8) !void {
        if (try self.ask(command) != expected) return error.WrongLocalResponse;
    }

    fn close(self: *Actor) !void {
        self.child.stdin.?.close(self.io);
        self.child.stdin = null;
        var extra: [1]u8 = undefined;
        if (self.child.stdout.?.readStreaming(self.io, &.{&extra})) |_| {
            return error.ExtraResponse;
        } else |err| if (err != error.EndOfStream) return err;
        if (!(try self.child.wait(self.io)).success()) return error.ActorFailed;
    }
};

const Actors = struct {
    a: *Actor,
    b: *Actor,

    fn both(self: Actors, command: u8) !void {
        try self.a.send(command, 4);
        try self.b.send(command, 4);
    }
};

const Play = struct {
    a: u8,
    b: u8,
    x: u8,
    y: u8,

    fn at(world: u2, timing: Timing, index: u8) Play {
        const a: u8 = world >> 1;
        const b: u8 = world & 1;
        const x = (index >> @intCast(a)) & 1;
        const view = if (timing == .early) 2 * b + x else b;
        return .{ .a = a, .b = b, .x = x, .y = (index >> @intCast(2 + view)) & 1 };
    }

    fn check(p: Play, actors: Actors, timing: Timing, trace: Trace) !void {
        const reverse = trace.schedule == .b_first or trace.schedule == .restored;
        const restored = trace.schedule == .restored;
        const x: Event = if (p.x == 0) .x0 else .x1;
        const y: Event = if (p.y == 0) .y0 else .y1;
        const tell: Event = if (p.x == 0) .tell0 else .tell1;
        var events = trace.events;
        try actors.both(6);
        if (restored or trace.schedule == .parked) {
            try take(&events, .park_a);
            try take(&events, .park_b);
            try actors.both(4);
        }
        if (restored) try restore(actors, &events);
        if (reverse) {
            try take(&events, if (timing == .early) .wait_b else y);
            try actors.b.send(p.b, if (timing == .early) 3 else p.y);
        }
        try take(&events, x);
        const choice = try actors.a.ask(p.a);
        if (choice != p.x) return error.WrongCommitment;
        if (restored) try restore(actors, &events);
        if (timing == .early) {
            try take(&events, tell);
            try actors.b.send(2 + choice, 4);
        }
        if (!reverse or timing == .early) {
            try take(&events, y);
            try actors.b.send(p.b, p.y);
        }
        if (timing == .late) {
            try take(&events, tell);
            try actors.b.send(2 + choice, 4);
        }
        if (restored) try restore(actors, &events);
        if (events.len != 0) return error.ExtraEvent;

        try actors.a.send(1 - p.a, 2);
        try actors.b.send(1 - p.b, 2);
        try actors.a.send(p.a, p.x);
        try actors.b.send(p.b, p.y);
        if (timing != .early and trace.schedule == .a_first) {
            for ([_]u8{ 2, 3 }) |command| {
                try actors.both(6);
                try actors.b.send(command, 2);
                try actors.b.send(p.b, p.y);
            }
        }
    }
};

fn take(events: *[]const Event, expected: Event) !void {
    if (events.len == 0 or events.*[0] != expected) return error.WrongControlEvent;
    events.* = events.*[1..];
}

fn restore(actors: Actors, events: *[]const Event) !void {
    try take(events, .restore);
    try actors.both(5);
}

const Counts = struct { winners: usize = 0, plays: usize = 0 };

fn compareWorlds(r: *const Run, worlds: u4, timing: Timing, counts: *Counts) !void {
    const mask = try std.fmt.allocPrint(r.arena, "{d}", .{worlds});
    const histories = try r.run(&.{ r.args[1], mask, @tagName(timing) }, "");
    const control = try r.parse(struct { size: u8, accepted: []const Record }, histories);
    const programs = try r.run(&.{ r.args[0], mask, @tagName(timing) }, "");
    const issued = try r.parse(struct { size: u8, accepted: []const Pair }, programs);
    const size: u8 = if (timing == .early) 64 else 16;
    if (control.size != size or issued.size != size) return error.WrongDomain;
    var n: usize = 0;
    candidates: for (0..size) |raw| {
        const index: u8 = @intCast(raw);
        var plays: [4]?Play = @splat(null);
        for (&plays, 0..) |*slot, w| {
            if (worlds & (@as(u4, 1) << @intCast(w)) == 0) continue;
            const play = Play.at(@intCast(w), timing, index);
            if (play.x ^ play.y != play.a & play.b) continue :candidates;
            slot.* = play;
        }
        if (n >= control.accepted.len or n >= issued.accepted.len) return error.MissingAssignment;
        const record = control.accepted[n];
        const pair = issued.accepted[n];
        if (record.index != index or pair.index != index) return error.WrongAssignment;
        n += 1;
        var a = try Actor.start(r, pair.a);
        defer a.child.kill(r.io);
        var b = try Actor.start(r, pair.b);
        defer b.child.kill(r.io);
        var traces = record.traces;
        for (plays, 0..) |possible, w| {
            const play = possible orelse continue;
            for (std.enums.values(Schedule)) |schedule| {
                errdefer std.debug.print(
                    "assignment {d}, world {d}, {t}, {t}\n",
                    .{ index, w, timing, schedule },
                );
                if (traces.len == 0 or traces[0].world != w or traces[0].schedule != schedule)
                    return error.WrongSchedule;
                try play.check(.{ .a = &a, .b = &b }, timing, traces[0]);
                traces = traces[1..];
                counts.plays += 1;
            }
        }
        if (traces.len != 0) return error.ExtraTrace;
        try a.close();
        try b.close();
        try r.requireEmpty();
    }
    if (n != control.accepted.len or n != issued.accepted.len) return error.ExtraAssignment;
    if (worlds == 15) {
        if (n != @as(usize, if (timing == .early) 2 else 0)) return error.WrongWinnerCount;
        if (timing == .early) {
            const first = issued.accepted[0];
            for ([_]Plan{ issued.accepted[1].a, first.b }) |foreign|
                try r.reject(&.{ r.args[2], first.a.trusted, foreign.image }, "", "WrongPlan");
        }
    }
    if (timing == .sealed and @popCount(worlds) == 3 and n != 2) return error.WrongWinnerCount;
    if (timing == .sealed and worlds == 9 and n != 4) return error.WrongWinnerCount;
    counts.winners += n;
}

pub fn compare(r: *Run) ![]const u8 {
    if (r.args.len != 3) return error.InvalidArguments;
    var counts = Counts{};
    for (1..16) |worlds| {
        for (std.enums.values(Timing)) |timing| {
            try compareWorlds(r, @intCast(worlds), timing, &counts);
        }
    }
    if (counts.winners != 386 or counts.plays != 2528) return error.WrongTotals;
    return "Checked 386 winning assignments and 2,528 private round transcripts per arm.\n";
}
