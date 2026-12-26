const std = @import("std");
const s = @import("praxis").strategy;
const oracle = @import("oracle").coordination;
const equal = std.testing.expectEqual;

fn node(i: usize) s.NodeId {
    return @fromBackingInt(@intCast(i));
}

const equal_bits = [_]s.NodeId{ node(0), node(1) };
const different_bits = [_]s.NodeId{ node(1), node(0) };
const worlds = [_]s.NodeId{ node(2), node(3), node(4), node(5) };

fn uniform(chooser: oracle.Chooser, disclosed: bool) !bool {
    const actor: s.Actor = @fromBackingInt(@intCast(@backingInt(chooser)));
    const count: usize = if (disclosed) 4 else 2;
    var moves: [4]s.Move = undefined;
    var nodes: [7]s.Node = undefined;
    nodes[0] = .success;
    nodes[1] = .failure;
    for (moves[0..count], 0..) |*move, i| {
        move.* = .{ .actor = actor, .history = @fromBackingInt(@intCast(i)), .actions = 2 };
    }
    for (0..4) |world| {
        const f = world / 2;
        const d = world % 2;
        const own = if (chooser == .source) f else d;
        const other = if (chooser == .source) d else f;
        const view = if (disclosed) 2 * own + other else own;
        nodes[2 + world] = .{ .choose = .{
            .move = @fromBackingInt(@intCast(view)),
            .children = if (f == d) &equal_bits else &different_bits,
        } };
    }
    nodes[6] = .{ .all = &worlds };
    const game = s.Game{ .moves = moves[0..count], .nodes = &nodes };
    var bindings: [4]s.Binding = undefined;
    var evidence: [7]s.Evidence = undefined;
    const work = s.Workspace{ .bindings = &bindings, .nodes = &evidence };
    var results: [16]s.Verdict = undefined;
    const search = try game.enumerate(work, &results);
    try equal(.exact, search.status());
    var seen: u16 = 0;
    var won = false;
    for (search.checked, 0..) |verdict, index| {
        var rows: [4]s.Local = undefined;
        const local = try game.project(index, actor, work, &rows);
        try equal(count, local.len);
        var table: u4 = 0;
        for (0..4) |world| {
            const key = switch (chooser) {
                .source => if (disclosed) world else world / 2,
                .site => if (disclosed) ([_]usize{ 0, 2, 1, 3 })[world] else world % 2,
            };
            try equal(key, @backingInt(local[key].history));
            const action: u4 = @intCast(local[key].action);
            table |= action << @intCast(world);
            try std.testing.expect(evidence[2 + world].reached);
            const required = (oracle.correct >> @intCast(world)) & 1;
            try equal(action == required, evidence[2 + world].verdict == .success);
        }
        const bit = @as(u16, 1) << table;
        try equal(0, seen & bit);
        seen |= bit;
        try equal(table == oracle.correct, verdict == .success);
        won = won or verdict == .success;
    }
    try equal(oracle.functions(chooser, disclosed), seen);
    return won;
}

test "§11.5 a central XOR solution cannot assign different lanes to the same private history" {
    var moves: [4]s.Move = undefined;
    for (&moves, 0..) |*move, i| move.* = .{
        .actor = @fromBackingInt(0),
        .history = @fromBackingInt(@intCast(i / 2)),
        .actions = 2,
        .committed = @intCast((i / 2) ^ (i % 2)),
    };
    const game = s.Game{ .moves = &moves, .nodes = &.{.success} };
    try std.testing.expectError(error.DuplicateView, game.domain());
    const central = @as(u16, 1) << oracle.correct;
    for (std.enums.values(oracle.Chooser)) |chooser| {
        try equal(0, oracle.functions(chooser, false) & central);
        try equal(central, oracle.functions(chooser, true) & central);
    }
}

test "§11.5 guaranteed codec routes before observation and after a charged denial" {
    const source = try uniform(.source, false);
    const read = try uniform(.source, true);
    const site = try uniform(.site, false);
    const sent = try uniform(.site, true);
    const Mode = enum { reliable, may_deny, try_first };
    for (std.enums.values(Mode)) |mode| {
        for (0..8) |grants| for (0..4) |credits| {
            const delegate = grants & 4 != 0 and (if (grants & 2 != 0) sent else site);
            const direct = mode != .try_first and credits >= 2 and delegate;
            const can_read = grants & 1 != 0 and credits >= 1;
            const denial = source or (can_read and credits - 1 >= 2 and delegate);
            const attempt = can_read and read and (mode == .reliable or denial);

            const r1 = grants & 1 != 0 and credits >= 1;
            const sd2 = grants & 6 == 6 and credits >= 2;
            const rsd3 = grants == 7 and credits == 3;
            try equal(mode != .try_first and sd2, direct);
            try equal(if (mode == .reliable) r1 else rsd3, attempt);
        };
    }
}
