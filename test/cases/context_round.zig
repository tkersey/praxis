const std = @import("std");
const p = @import("praxis");
const Round = p.law.context.Round;
const Limits = p.data.DerivationLimits;
const compile = p.compiler.context.compileRound;
const project = p.compiler.context.projectRound;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;

fn checkChoice(expected: ?u1, decision: anytype, own: u1, disclosed: ?u1) !void {
    if (expected) |value| {
        try equal(value, try decision.choose(own, disclosed));
    } else {
        try reject(error.InvalidObservation, decision.choose(own, disclosed));
    }
}

fn compare(source: Round) !void {
    const early = source.disclosure == .early;
    const total: u8 = if (early) 64 else 16;
    var limits = Limits{};
    const result = try compile(source, &limits);
    try equal(total, result.total);
    var winners: u64 = 0;
    for (0..total) |i| {
        const index: u8 = @intCast(i);
        errdefer std.debug.print("round {any}, policy {d}\n", .{ source, index });
        var left: [2]?u1 = @splat(null);
        var right: [2][3]?u1 = @splat(@splat(null));
        var wins = true;
        for (0..4) |world| {
            const bit = @as(u4, 1) << @intCast(world);
            if (source.worlds & bit == 0) continue;
            const a = world / 2;
            const b = world % 2;
            const x: u1 = @truncate(index >> @intCast(a));
            const row = if (early) 2 * b + x else b;
            const y: u1 = @truncate(index >> @intCast(2 + row));
            left[a] = x;
            right[b][if (early) @as(usize, x) else 2] = y;
            if ((x ^ y) != @intFromBool(source.target & bit != 0)) wins = false;
        }
        if (!wins) {
            try reject(error.InvalidProgram, project(source, index, &limits));
            continue;
        }
        winners |= @as(u64, 1) << @intCast(i);
        const pair = try project(source, index, &limits);
        for ([_]u1{ 0, 1 }) |own| {
            for ([_]?u1{ 0, 1, null }, 0..) |seen, slot| {
                try checkChoice(if (seen == null) left[own] else null, pair.a, own, seen);
                try checkChoice(right[own][slot], pair.b, own, seen);
            }
        }
    }
    try equal(winners, result.winners);
    try reject(error.InvalidProgram, project(source, total, &limits));
}

test "P1.5 D every domain and Boolean goal preserves exactly the reachable private choices" {
    for (std.enums.values(@TypeOf((Round{}).disclosure))) |timing| {
        for (1..16) |worlds| for (0..16) |target| {
            try compare(.{
                .worlds = @intCast(worlds),
                .target = @intCast(target),
                .disclosure = timing,
            });
        };
    }
}

test "P1.5 D moving disclosure past commitment invalidates both joint policies" {
    var limits = Limits{};
    const early = Round{ .disclosure = .early };
    const late = Round{ .disclosure = .late };
    const mask = (@as(u64, 1) << 10) | (@as(u64, 1) << 57);
    try equal(mask, (try compile(early, &limits)).winners);
    try equal(0, (try compile(late, &limits)).winners);
    try equal(0, (try compile(.{}, &limits)).winners);
    try reject(error.InvalidProgram, project(late, 10, &limits));
    try reject(error.InvalidProgram, project(.{ .target = 0, .disclosure = .early }, 10, &limits));
    try reject(error.EmptyDomain, compile(.{ .worlds = 0 }, &limits));
    try reject(error.EmptyDomain, project(.{ .worlds = 0 }, 0, &limits));
}

test "P1.5 D exhaustion cannot stand in for an empty set of joint policies" {
    const source = Round{ .disclosure = .early };
    var limits = Limits{};
    const initial = limits.max_work;
    const result = try compile(source, &limits);
    const cost = initial - limits.max_work;
    var tight = Limits{ .max_work = cost - 1 };
    try reject(error.Exhausted, compile(source, &tight));
    tight.max_work = cost;
    try equal(result.winners, (try compile(source, &tight)).winners);
    try equal(0, tight.max_work);

    const before = limits.max_work;
    _ = try project(source, 10, &limits);
    const needed = before - limits.max_work;
    tight.max_work = needed - 1;
    try reject(error.Exhausted, project(source, 10, &tight));
    tight.max_work = needed;
    const pair = try project(source, 10, &tight);
    try equal(0, tight.max_work);
    try equal(1, try pair.a.choose(1, null));
    try equal(0, try pair.b.choose(1, 1));
}

test "P1.5 D an omitted world needs no branches and a short graph never becomes a verdict" {
    const source = Round{ .worlds = 7 };
    const exact = Limits{ .max_states = 12, .max_edges = 21 };
    var at = exact;
    const result = try compile(source, &at);
    try equal(2, @popCount(result.winners));
    const index: u8 = @intCast(@ctz(result.winners));
    _ = try project(source, index, &at);
    inline for (.{ "max_states", "max_edges", "max_frontier_bytes" }) |field| {
        var short = exact;
        @field(short, field) = if (comptime std.mem.eql(u8, field, "max_frontier_bytes"))
            0
        else
            @field(short, field) - 1;
        try reject(error.Exhausted, compile(source, &short));
        try reject(error.Exhausted, project(source, index, &short));
    }
    const signal = std.atomic.Value(bool).init(true);
    var expired = Limits{ .expired = &signal };
    try reject(error.Exhausted, compile(source, &expired));
    try reject(error.Exhausted, project(source, index, &expired));
}

test "P1.5 D a restored actor cannot switch roles or take another joint policy" {
    const issue = p.compiler.context.issueRound;
    const source = Round{ .disclosure = .early };
    var limits = Limits{};
    const pair = try issue(source, 10, &limits);
    const other = try issue(source, 57, &limits);
    const alloc = std.testing.allocator;
    const plan = try p.check.admit(alloc, pair.b.bytes(), pair.b.trusted, .{});
    defer plan.deinit();
    const start = try p.run.enter(plan, .{ .identity = pair.b.trusted, .class = 0 });
    const wait = try p.run.step(plan, start, 1);
    try equal(3, wait.output);
    try equal(start, wait.cut);
    const told = try p.run.step(plan, wait.cut, 3);
    try equal(4, told.output);
    var storage: [p.run.cut_size]u8 = undefined;
    const bytes = try p.run.freeze(plan, told.cut, &storage);
    for ([_]@TypeOf(pair.a){ pair.a, other.b }) |wrong| {
        const foreign = try p.check.admit(alloc, wrong.bytes(), wrong.trusted, .{});
        defer foreign.deinit();
        try reject(error.WrongPlan, p.run.restore(foreign, bytes));
    }
    const restored = try p.run.restore(plan, bytes);
    const chosen = try p.run.step(plan, restored, 1);
    try equal(0, chosen.output);
    try equal(chosen, try p.run.step(plan, chosen.cut, 1));
}

test "P1.5 D the exact issue budget covers both roles together" {
    const issue = p.compiler.context.issueRound;
    const source = Round{ .disclosure = .early };
    var limits = Limits{};
    const before = limits.max_work;
    const pair = try issue(source, 10, &limits);
    const cost = before - limits.max_work;
    var short = Limits{ .max_work = cost - 1 };
    try reject(error.Exhausted, issue(source, 10, &short));
    var exact = Limits{ .max_work = cost };
    const next = try issue(source, 10, &exact);
    try equal(0, exact.max_work);
    try std.testing.expectEqualSlices(u8, pair.a.bytes(), next.a.bytes());
    try std.testing.expectEqualSlices(u8, pair.b.bytes(), next.b.bytes());
    try reject(error.InvalidProgram, issue(.{}, 10, &limits));
}
