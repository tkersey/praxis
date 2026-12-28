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
    try sameDeployment(pair.delivery.?, next.delivery.?);
    try reject(error.InvalidProgram, issue(.{}, 10, &limits));
}

fn sameDeployment(first: anytype, second: @TypeOf(first)) !void {
    try std.testing.expectEqualSlices(u8, first.bytes(), second.bytes());
    try equal(first.trusted, second.trusted);
}

test "§2.6 a fixed recipient program does not identify the sender's policy" {
    const issue = p.compiler.context.issueRound;
    const source = Round{ .target = 0, .disclosure = .early };
    var limits = Limits{};
    const inverted = try issue(source, 41, &limits);
    const direct = try issue(source, 42, &limits);
    try sameDeployment(inverted.b, direct.b);
    try std.testing.expect(!inverted.a.trusted.eql(direct.a.trusted));
}

test "§2.6 the custodian alone distinguishes unreachable partner histories" {
    const issue = p.compiler.context.issueRound;
    const source = Round{ .worlds = 7, .target = 0, .disclosure = .early };
    var limits = Limits{};
    const left = try project(source, 41, &limits);
    const right = try project(source, 42, &limits);
    try reject(error.InvalidObservation, left.b.choose(1, 0));
    try equal(0, try right.b.choose(1, 0));
    try equal(1, try left.b.choose(1, 1));
    try reject(error.InvalidObservation, right.b.choose(1, 1));
    const inverted = try issue(source, 41, &limits);
    const direct = try issue(source, 42, &limits);
    try sameDeployment(inverted.b, direct.b);
    const one = Round{ .worlds = 1, .target = 0, .disclosure = .early };
    const first = try issue(one, 0, &limits);
    const other = try issue(one, 8, &limits);
    try sameDeployment(first.a, other.a);
}

fn checkPolicy(images: anytype, policy: u8, image: anytype) !void {
    if (images[policy]) |prior| return sameDeployment(prior, image);
    for (images) |saved| {
        if (saved) |other| try std.testing.expect(!other.trusted.eql(image.trusted));
    }
    images[policy] = image;
}

fn comparePolicies(source: Round) !void {
    const issue = p.compiler.context.issueRound;
    var limits = Limits{};
    var winners = (try compile(source, &limits)).winners;
    if (winners == 0) return;
    const first = try issue(source, @intCast(@ctz(winners)), &limits);
    const Image = @TypeOf(first.a);
    var a: [4]?Image = @splat(null);
    var b: [16]?Image = @splat(null);
    while (winners != 0) : (winners &= winners - 1) {
        const i: u8 = @intCast(@ctz(winners));
        const pair = try issue(source, i, &limits);
        try std.testing.expect(!pair.a.trusted.eql(pair.b.trusted));
        try equal(source.disclosure == .early, pair.delivery != null);
        try checkPolicy(&a, i % 4, pair.a);
        try checkPolicy(&b, i / 4, pair.b);
    }
}

test "§2.6 deployed bytes depend only on the round, role and local policy" {
    for (std.enums.values(@TypeOf((Round{}).disclosure))) |timing| {
        for (1..16) |worlds| for (0..16) |target| {
            try comparePolicies(.{
                .worlds = @intCast(worlds),
                .target = @intCast(target),
                .disclosure = timing,
            });
        };
    }
}

test "§2.6 a shared local program cannot replace the custodian's saved delivery" {
    const issue = p.compiler.context.issueRound;
    const source = Round{ .worlds = 7, .target = 0, .disclosure = .early };
    var limits = Limits{};
    const left = try issue(source, 41, &limits);
    const right = try issue(source, 42, &limits);
    try sameDeployment(left.b, right.b);
    const channel = left.delivery.?;
    const alloc = std.testing.allocator;
    const plan = try p.check.admit(alloc, channel.bytes(), channel.trusted, .{});
    defer plan.deinit();
    const start = try p.run.enter(plan, .{ .identity = channel.trusted, .class = 0 });
    const told = try p.run.step(plan, start, 2);
    try equal(4, told.output);
    var storage: [p.run.cut_size]u8 = undefined;
    const bytes = try p.run.freeze(plan, told.cut, &storage);
    for ([_]@TypeOf(channel){ left.a, left.b, right.delivery.? }) |wrong| {
        const other = try p.check.admit(alloc, wrong.bytes(), wrong.trusted, .{});
        defer other.deinit();
        try reject(error.WrongPlan, p.run.restore(other, bytes));
    }
    const saved = try p.run.restore(plan, bytes);
    for ([_]u16{ 1, 2, 3 }) |action| {
        const refusal = try p.run.step(plan, saved, action);
        try equal(2, refusal.output);
        try equal(saved, refusal.cut);
    }
    try equal(4, (try p.run.step(plan, saved, 0)).output);
}
