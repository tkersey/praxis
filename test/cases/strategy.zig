const std = @import("std");
const s = @import("praxis").strategy;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;

const alice: s.Actor = @fromBackingInt(@intCast(0));
const bob: s.Actor = @fromBackingInt(@intCast(1));

fn bit(i: usize) u64 {
    return @as(u64, 1) << @intCast(i);
}

fn move(actor: s.Actor, history: usize, actions: u8) s.Move {
    return .{ .actor = actor, .history = @fromBackingInt(@intCast(history)), .actions = actions };
}

fn node(i: usize) s.NodeId {
    return @fromBackingInt(@intCast(i));
}

fn choose(i: usize, children: []const s.NodeId) s.Node {
    return .{ .choose = .{ .move = @fromBackingInt(@intCast(i)), .children = children } };
}

const Scratch = struct {
    bindings: [9]s.Binding = undefined,
    nodes: [21]s.Evidence = undefined,

    fn work(self: *Scratch) s.Workspace {
        return .{ .bindings = &self.bindings, .nodes = &self.nodes };
    }
};

test "§2.6 selected events retain commitments, wildcards, evidence and unresolved work" {
    var moves = [_]s.Move{ move(alice, 7, 2), move(bob, 0, 2) };
    const nodes = [_]s.Node{
        .success,
        .failure,
        .unresolved,
        choose(1, &.{ node(0), node(2) }),
        choose(0, &.{ node(3), node(1) }),
        .{ .all = &.{ node(4), node(4) } },
    };
    const game = s.Game{ .moves = &moves, .nodes = &nodes };
    var scratch: Scratch = .{};
    const work = scratch.work();
    var results: [4]s.Verdict = undefined;
    try equal(.exhausted, (try game.enumerate(work, results[0..0])).status());
    const first = try game.enumerate(work, results[0..2]);
    try equal(.partial, first.status());
    try equal(4, first.total);
    try equal(2, first.checked.len);
    const complete = try game.enumerate(work, &results);
    try equal(.partial, complete.status());
    try std.testing.expectEqualSlices(
        s.Verdict,
        &.{ .success, .failure, .unresolved, .failure },
        complete.checked,
    );
    try equal(.failure, try game.inspect(1, work));
    try expect(work.nodes[4].reached and work.nodes[1].reached);
    try expect(!work.nodes[3].reached and !work.bindings[1].reached);
    try equal(0, (try game.project(1, bob, work, &.{})).len);
    try equal(.success, try game.inspect(0, work));
    try expect(work.nodes[3].reached and work.bindings[1].reached);
    moves[0].committed = 1;
    const restricted = try game.enumerate(work, &results);
    try equal(.exact, restricted.status());
    try std.testing.expectEqualSlices(s.Verdict, &.{ .failure, .failure }, restricted.checked);
    try expectError(error.InvalidProgram, game.inspect(2, work));
    const both = s.Game{
        .moves = &.{},
        .nodes = &.{ .failure, .unresolved, .{ .all = &.{ node(1), node(0) } } },
    };
    try equal(.failure, try both.inspect(0, work));
}

test "§2.6 invalid graphs, duplicated private views, overflow and empty coverage are distinct" {
    var moves = [_]s.Move{ move(alice, 0, 2), move(alice, 0, 2) };
    var game = s.Game{ .moves = &moves, .nodes = &.{.success} };
    try expectError(error.DuplicateView, game.domain());
    moves[1].actor = bob;
    moves[1].committed = 2;
    try expectError(error.InvalidMove, game.domain());
    moves[1].committed = null;
    game.nodes = &.{ .success, choose(0, &.{node(0)}) };
    try expectError(error.InvalidBranch, game.domain());
    game.nodes = &.{.{ .all = &.{node(0)} }};
    try expectError(error.InvalidBranch, game.domain());
    game.nodes = &.{.{ .all = &.{} }};
    try expectError(error.EmptyDomain, game.domain());
    game.nodes = &.{};
    try expectError(error.EmptyDomain, game.inspect(0, .{ .bindings = &.{}, .nodes = &.{} }));
    game.nodes = &.{.success};
    try expectError(error.InsufficientSpace, game.inspect(0, .{ .bindings = &.{}, .nodes = &.{} }));
    var many: [64]s.Move = undefined;
    for (&many, 0..) |*m, i| m.* = move(alice, i, 2);
    game.moves = &many;
    try expectError(error.DomainOverflow, game.domain());
}

test "§2.6 checking large private views keeps declaration order and sees changed commitments" {
    var moves: [1025]s.Move = undefined;
    var bindings: [moves.len + 1]s.Binding = undefined;
    var evidence: [1]s.Evidence = undefined;
    const game = s.Game{ .moves = &moves, .nodes = &.{.success} };
    const work = s.Workspace{ .bindings = bindings[1..], .nodes = &evidence };
    for (&moves, 0..) |*m, i| {
        m.* = move(alice, (i * 101) % moves.len, 2);
        if (i != 1 and i != 513) m.committed = @intCast(i & 1);
    }
    try equal(4, try game.domain());
    for (0..4) |program| {
        try equal(.success, try game.inspect(program, work));
        for (work.bindings, 0..) |binding, i| {
            const expected = if (i == 1) program & 1 else if (i == 513) program >> 1 else i & 1;
            try equal(expected, binding.action);
        }
    }
    const last = &moves[moves.len - 1];
    last.* = moves[0];
    for ([_]s.Workspace{
        .{ .bindings = work.bindings[0 .. moves.len - 1], .nodes = &evidence },
        .{ .bindings = work.bindings, .nodes = &.{} },
    }) |short| {
        try expectError(error.InsufficientSpace, game.inspect(0, short));
        try expectError(error.InsufficientSpace, game.enumerate(short, &.{}));
        try expectError(error.InsufficientSpace, game.project(0, alice, short, &.{}));
    }
    try expectError(error.DuplicateView, game.domain());
    try expectError(error.DuplicateView, game.inspect(0, work));
    last.actor = bob;
    last.committed = 1;
    try equal(.success, try game.inspect(0, work));
    try equal(1, work.bindings[moves.len - 1].action);
    last.* = moves[moves.len - 2];
    last.committed = 2;
    try expectError(error.DuplicateView, game.inspect(0, work));
    last.actions = 0;
    try expectError(error.InvalidMove, game.inspect(0, work));
}

const World = struct { a: u8, b: u8, required: u8 };
const Channel = enum { sealed, early, late, shared };

const Round = struct {
    moves: [9]s.Move = undefined,
    nodes: [21]s.Node = undefined,
    edges: [18][2]s.NodeId = undefined,
    roots: [6]s.NodeId = undefined,

    fn game(self: *Round, worlds: []const World, side: usize, channel: Channel) s.Game {
        const count = side * @as(usize, if (channel == .early or channel == .shared) 3 else 2);
        for (self.moves[0..side], 0..) |*m, i| m.* = move(alice, i, 2);
        for (self.moves[side..count], 0..) |*m, i| m.* = move(bob, i, 2);
        self.nodes[0] = .success;
        self.nodes[1] = .failure;
        for (worlds, 0..) |w, i| {
            const base = i * 3;
            for (0..2) |x| {
                const observation = switch (channel) {
                    .sealed, .late => w.b,
                    .early => 2 * w.b + x,
                    .shared => 2 * w.b + @as(u8, @intFromBool(w.a == 2)),
                };
                for (0..2) |y| self.edges[base + x][y] = node(@intFromBool(x ^ y != w.required));
                self.nodes[base + 2 + x] = choose(side + observation, &self.edges[base + x]);
                self.edges[base + 2][x] = node(base + 2 + x);
            }
            self.nodes[base + 4] = choose(w.a, &self.edges[base + 2]);
            self.roots[i] = node(base + 4);
        }
        const end = 2 + 3 * worlds.len;
        self.nodes[end] = .{ .all = self.roots[0..worlds.len] };
        return .{ .moves = self.moves[0..count], .nodes = self.nodes[0 .. end + 1] };
    }
};

fn lookup(table: []const s.Local, history: u8) !u8 {
    for (table) |row| if (@backingInt(row.history) == history) return row.action;
    return error.MissingLocalAction;
}

const Schedule = enum { a_first, b_first, parked, restored };

const Player = struct {
    view: u8,
    answer: ?u8 = null,

    fn save(self: Player) [2]u8 {
        return .{ self.view, self.answer orelse 255 };
    }

    fn restore(bytes: [2]u8) Player {
        return .{ .view = bytes[0], .answer = if (bytes[1] == 255) null else bytes[1] };
    }

    fn commit(self: *Player, table: []const s.Local) !u8 {
        if (self.answer == null) self.answer = try lookup(table, self.view);
        return self.answer.?;
    }
};

fn play(
    w: World,
    channel: Channel,
    schedule: Schedule,
    left: []const s.Local,
    right: []const s.Local,
) ![2]u8 {
    var a = Player{ .view = w.a };
    var b = Player{
        .view = if (channel == .shared) w.b * 2 + @as(u8, @intFromBool(w.a == 2)) else w.b,
    };
    if (schedule == .parked or schedule == .restored) {
        a = Player.restore(a.save());
        b = Player.restore(b.save());
    }
    if ((schedule == .b_first or schedule == .restored) and channel != .early)
        _ = try b.commit(right);
    const x = try a.commit(left);
    if (schedule == .restored) {
        a = Player.restore(a.save());
        b = Player.restore(b.save());
    }
    if (channel == .early) b.view = b.view * 2 + x;
    const y = try b.commit(right);
    if (channel == .late) b.view = b.view * 2 + x;
    if (schedule == .restored) b = Player.restore(b.save());
    try equal(y, try b.commit(right));
    return .{ try a.commit(left), y };
}

fn checkRound(
    worlds: []const World,
    side: usize,
    channel: Channel,
    total: u64,
    expected: usize,
) !void {
    var tree: Round = .{};
    const game = tree.game(worlds, side, channel);
    var scratch: Scratch = .{};
    var results: [512]s.Verdict = undefined;
    const search = try game.enumerate(scratch.work(), &results);
    try equal(.exact, search.status());
    try equal(total, search.total);
    var winners: usize = 0;
    var policies: [6]u64 = @splat(0);
    for (search.checked, 0..) |verdict, index| {
        var a: [3]s.Local = undefined;
        var b: [6]s.Local = undefined;
        const left = try game.project(index, alice, scratch.work(), &a);
        const right = try game.project(index, bob, scratch.work(), &b);
        var passes = true;
        for (worlds, 0..) |w, ordinal| {
            const x: u8 = @intFromBool(index & bit(w.a) != 0);
            const view = switch (channel) {
                .sealed, .late => w.b,
                .early => w.b * 2 + x,
                .shared => w.b * 2 + @as(u8, @intFromBool(w.a == 2)),
            };
            const y: u8 = @intFromBool(index & bit(side + view) != 0);
            for (std.enums.values(Schedule)) |schedule| {
                const actual = try play(w, channel, schedule, left, right);
                try equal(x, actual[0]);
                try equal(y, actual[1]);
            }
            const succeeds = x ^ y == w.required;
            const branch = scratch.nodes[@backingInt(tree.roots[ordinal])];
            try expect(branch.reached);
            try equal(succeeds, branch.verdict == .success);
            if (succeeds and total <= 64) policies[ordinal] |= bit(index);
            if (!succeeds) passes = false;
        }
        try equal(passes, verdict == .success);
        winners += @intFromBool(passes);
    }
    try equal(expected, winners);
    if (total <= 64) {
        const uniform = s.Observation{ .allowed = policies[0..worlds.len], .goal = .one };
        const all = bit(worlds.len) - 1;
        const decision = try uniform.decide(all);
        if (winners == 0) {
            try equal(all, decision.conflict);
        } else {
            try equal(winners, @popCount(decision.menu));
        }
    }
}

test "P1.5 D sealed, disclosed and restored actor projections on every private policy" {
    const worlds = [_]World{
        .{ .a = 0, .b = 0, .required = 0 }, .{ .a = 0, .b = 1, .required = 0 },
        .{ .a = 1, .b = 0, .required = 0 }, .{ .a = 1, .b = 1, .required = 1 },
    };
    try checkRound(&worlds, 2, .sealed, 16, 0);
    try checkRound(&worlds, 2, .late, 16, 0);
    try checkRound(&worlds, 2, .early, 64, 2);
    try checkRound(&.{ worlds[0], worlds[3] }, 2, .sealed, 16, 4);
    for (0..4) |skip| {
        try checkRound(worlds[skip..][0..1], 2, .sealed, 16, 8);
        var triple: [3]World = undefined;
        for (0..3) |i| triple[i] = worlds[if (i < skip) i else i + 1];
        try checkRound(&triple, 2, .sealed, 16, 2);
    }
}

test "E3 six-equation private cycle needs only one authorized shared bit" {
    const worlds = [_]World{
        .{ .a = 0, .b = 0, .required = 0 }, .{ .a = 0, .b = 1, .required = 0 },
        .{ .a = 1, .b = 1, .required = 0 }, .{ .a = 1, .b = 2, .required = 0 },
        .{ .a = 2, .b = 2, .required = 0 }, .{ .a = 2, .b = 0, .required = 1 },
    };
    try checkRound(&worlds, 3, .sealed, 64, 0);
    try checkRound(&worlds, 3, .shared, 512, 8);
}

fn available(allowed: []const u64, worlds: u64) u64 {
    var actions: u64 = 0;
    next: for (0..3) |a| {
        for (allowed, 0..) |row, w| {
            if (worlds & bit(w) != 0 and row & bit(a) == 0) continue :next;
        }
        actions |= bit(a);
    }
    return actions;
}

test "E3 all 512 relations and five partitions agree on every program and minimal conflict" {
    const partitions = [_][3]u8{
        .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
    };
    const moves = [_]s.Move{ move(alice, 0, 3), move(alice, 1, 3), move(alice, 2, 3) };
    var solvable: usize = 0;
    var impossible: usize = 0;
    for (0..512) |relation| {
        const allowed = [_]u64{ relation & 7, relation >> 3 & 7, relation >> 6 };
        const problem = s.Observation{ .allowed = &allowed, .goal = .one };
        var edges: [3][3]s.NodeId = undefined;
        for (allowed, 0..) |row, w| {
            for (0..3) |a| edges[w][a] = node(@intFromBool(row & bit(a) == 0));
        }
        for (partitions) |partition| {
            var blocks: [3]u64 = @splat(0);
            for (partition, 0..) |label, w| blocks[label] |= bit(w);
            var n: usize = 0;
            var product: usize = 1;
            for (blocks) |worlds| {
                if (worlds == 0) continue;
                n += 1;
                switch (try problem.decide(worlds)) {
                    .menu => |menu| {
                        try equal(available(&allowed, worlds), menu);
                        product *= @popCount(menu);
                    },
                    .conflict => |core| {
                        try expect(core != 0 and core & ~worlds == 0);
                        try equal(0, available(&allowed, core));
                        for (0..3) |w| {
                            if (core & bit(w) != 0) {
                                try expect(available(&allowed, core ^ bit(w)) != 0);
                            }
                        }
                        product = 0;
                    },
                }
            }
            const game = s.Game{ .moves = moves[0..n], .nodes = &.{
                .success,
                .failure,
                choose(partition[0], &edges[0]),
                choose(partition[1], &edges[1]),
                choose(partition[2], &edges[2]),
                .{ .all = &.{ node(2), node(3), node(4) } },
            } };
            var scratch: Scratch = .{};
            var rows: [27]s.Verdict = undefined;
            const search = try game.enumerate(scratch.work(), &rows);
            try equal(.exact, search.status());
            try equal(([_]usize{ 1, 3, 9, 27 })[n], search.checked.len);
            var count: usize = 0;
            for (search.checked, 0..) |verdict, i| {
                const policy = [3]usize{ i % 3, i / 3 % 3, i / 9 };
                var direct = true;
                for (partition, allowed) |label, row| {
                    if (row & bit(policy[label]) == 0) direct = false;
                }
                try equal(direct, verdict == .success);
                count += @intFromBool(direct);
            }
            try equal(product, count);
            if (count == 0) impossible += 1 else solvable += 1;
        }
    }
    try equal(1289, solvable);
    try equal(1271, impossible);
}

test "§7.3 E3 retain minimal permissions by price including adverse and inconclusive outcomes" {
    const problem = s.Observation{ .allowed = &.{ 6, 5, 3 }, .goal = .one };
    try equal(7, (try problem.decide(7)).conflict);
    for (0..3) |w| try equal(bit(w), (try problem.decide(7 ^ bit(w))).menu);
    const probes = [_]s.Probe{
        .{ .outcomes = &.{ 1, 6 }, .price = 5 },
        .{ .outcomes = &.{ 2, 5 }, .price = 1 },
        .{ .outcomes = &.{ 4, 3 }, .price = 1 },
        .{ .outcomes = &.{ 1, 6, 7 }, .price = 0 },
    };
    var steps: [8]s.Step = undefined;
    var output: [4]s.Alternative = undefined;
    const plans = try problem.plans(7, &probes, 5, 16, &steps, &output);
    try equal(.exact, plans.status());
    try equal(plans.total, plans.checked);
    try equal(3, plans.alternatives.len);
    for (plans.alternatives, [_]usize{ 1, 2, 0 }) |alternative, w| {
        try equal(bit(w), alternative.probes);
        const first = try problem.derive(7, &probes, alternative.probes, &steps);
        try equal(w, first.probe.index);
        try equal(probes[w].price, first.probe.cost);
        try equal(alternative.cost, first.probe.cost);
        try equal(7 ^ bit(w), steps[@intCast(bit(w))].menu);
        try equal(bit(w), steps[@intCast(7 ^ bit(w))].menu);
    }
    try equal(.impossible, try problem.derive(7, &probes, 8, &steps));
    const cheap = try problem.plans(7, &probes, 1, 16, &steps, &output);
    try equal(2, cheap.alternatives.len);
    const exhausted = try problem.plans(7, &probes, 1, 0, &steps, &output);
    try equal(.exhausted, exhausted.status());
    try equal(0, exhausted.checked);
    try expect(exhausted.total > exhausted.checked);
    const partial = try problem.plans(7, &probes, 5, 16, &steps, output[0..2]);
    try equal(.partial, partial.status());
    try equal(2, partial.alternatives.len);
    try expect(partial.checked < partial.total);
    const sealed = try problem.plans(7, &.{}, 5, 1, &steps, &output);
    try equal(sealed.checked, sealed.total);
    try equal(0, sealed.alternatives.len);
    const incomplete = [_]s.Probe{.{ .outcomes = &.{ 1, 2 }, .price = 0 }};
    try expectError(error.InvalidProbe, problem.derive(7, &incomplete, 1, &steps));
    try expectError(error.InvalidProbe, problem.derive(7, &probes, 16, &steps));
    try expectError(error.InvalidObservation, problem.decide(8));
    try expectError(error.InsufficientSpace, problem.derive(7, &probes, 1, steps[0..7]));
}

test "§7.3 two active worlds always take four scratch entries" {
    var allowed: [64]u64 = @splat(0);
    allowed[0] = 1;
    const problem = s.Observation{ .allowed = &allowed, .goal = .one };
    var steps: [4]s.Step = undefined;
    var output: [1]s.Alternative = undefined;
    for ([_]usize{ 1, 63 }) |other| {
        allowed[other] = bit(63);
        const active = 1 | bit(other);
        const probes = [_]s.Probe{.{ .outcomes = &.{ 5, bit(other), 4 }, .price = 7 }};
        const plans = try problem.plans(active, &probes, 7, 2, &steps, &output);
        try equal(.exact, plans.status());
        try equal(1, plans.alternatives.len);
        try equal(s.Alternative{ .probes = 1, .cost = 7 }, plans.alternatives[0]);
        const short = steps[0..3];
        try expectError(
            error.InsufficientSpace,
            problem.plans(active, &probes, 7, 2, short, &output),
        );
        const cheap = try problem.plans(active, &probes, 6, 2, &steps, &output);
        try equal(.exact, cheap.status());
        try equal(0, cheap.alternatives.len);
        const limited = try problem.plans(active, &probes, 7, 1, &steps, &output);
        try equal(.partial, limited.status());
        try equal(1, limited.checked);
        try equal(0, limited.alternatives.len);
    }
    try expectError(error.DomainOverflow, problem.plans(~@as(u64, 0), &.{}, 0, 1, &steps, &output));
    try expectError(error.InsufficientSpace, problem.derive(9, &.{}, 0, &steps));
}

test "§7.3 every renaming preserves the cheapest two singleton questions and their follow-ups" {
    const names = [_]u64{ bit(2), bit(27), bit(63) };
    const active = names[0] | names[1] | names[2];
    const pairs = [_]s.Alternative{
        .{ .probes = 6, .cost = 3 },
        .{ .probes = 3, .cost = 6 },
        .{ .probes = 5, .cost = 7 },
    };
    var steps: [8]s.Step = undefined;
    var output: [3]s.Alternative = undefined;
    try equal(steps.len, try s.Policy.requiredSteps(active));
    try expectError(error.InvalidObservation, s.Policy.requiredSteps(0));
    const invalid = s.Policy{ .active = active, .steps = steps[0..7] };
    try expectError(error.InsufficientSpace, invalid.lookup(bit(63)));
    for (names) |a| for (names) |b| {
        if (a == b) continue;
        const ids = [_]u64{ a, b, active ^ a ^ b };
        var allowed: [64]u64 = @splat(0);
        const problem = s.Observation{ .allowed = &allowed, .goal = .full_menu };
        var outcomes: [3][2]u64 = undefined;
        var probes: [3]s.Probe = undefined;
        for (ids, [_]u32{ 5, 1, 2 }, 0..) |id, price, i| {
            allowed[@ctz(id)] = bit(i);
            outcomes[i] = .{ id, ~id };
            probes[i] = .{ .outcomes = &outcomes[i], .price = price };
        }
        const plans = try problem.plans(active, &probes, 7, 8, &steps, &output);
        try equal(.exact, plans.status());
        try std.testing.expectEqualSlices(s.Alternative, &pairs, plans.alternatives);
        for (0..8) |selected| {
            const policy = try problem.policy(active, &probes, selected, &steps);
            try expectError(error.InvalidObservation, policy.lookup(0));
            try expectError(error.InvalidObservation, policy.lookup(active | 1));
            const first = try policy.lookup(active);
            for (pairs) |pair| {
                if (selected & pair.probes != pair.probes) continue;
                try equal(@ctz(pair.probes), first.probe.index);
                try equal(pair.cost, first.probe.cost);
                break;
            } else try equal(.impossible, first);
            for (ids, 0..) |id, i| {
                try equal(bit(i), (try policy.lookup(id)).menu);
                const next = try policy.lookup(active ^ id);
                for ([_]usize{ 1, 2, 0 }) |j| {
                    if (i == j or selected & bit(j) == 0) continue;
                    try equal(j, next.probe.index);
                    try equal(probes[j].price, next.probe.cost);
                    break;
                } else try equal(.impossible, next);
            }
        }
        try expectError(error.InvalidProbe, problem.policy(active, &probes, 8, &steps));
        try expectError(error.InsufficientSpace, problem.policy(active, &probes, 7, steps[0..7]));
    };
}

test "§7.3 dominated probe sets do not require a scan of their numeric interval" {
    var problem = s.Observation{ .allowed = &.{ 3, 5 }, .goal = .one };
    const probes: [63]s.Probe = @splat(.{ .outcomes = &.{ 1, 2 }, .price = 1 });
    var steps: [4]s.Step = undefined;
    var output: [63]s.Alternative = undefined;
    const total = bit(63);
    const empty = try problem.plans(3, &probes, 1, 0, &steps, &output);
    try equal(.exhausted, empty.status());
    try equal(0, empty.visited);
    const blocked = try problem.plans(3, &probes, 1, total, &steps, output[0..0]);
    try equal(.exhausted, blocked.status());
    try equal(0, blocked.checked);
    try equal(1, blocked.visited);
    for ([_]u64{ 16, total }) |limit| {
        const uniform = try problem.plans(3, &probes, 1, limit, &steps, &output);
        try equal(1, uniform.visited);
        try equal(limit, uniform.checked);
        try equal(total, uniform.total);
        try equal(if (limit == total) s.Status.exact else s.Status.partial, uniform.status());
        try equal(1, uniform.alternatives.len);
        try equal(s.Alternative{ .probes = 0, .cost = 0 }, uniform.alternatives[0]);
    }
    problem.goal = .full_menu;
    for ([_]u64{ 15, total }) |limit| {
        const separate = try problem.plans(3, &probes, 1, limit, &steps, &output);
        const singles: usize = if (limit == total) 63 else 4;
        try equal(singles + 1, separate.visited);
        try equal(limit, separate.checked);
        try equal(singles, separate.alternatives.len);
        for (separate.alternatives, 0..) |choice, i| {
            try equal(s.Alternative{ .probes = bit(i), .cost = 1 }, choice);
        }
    }
}

test "§7.3 deciding the empty set needs no subset table writes" {
    const probes = [_]s.Probe{.{ .outcomes = &.{ 1, 2 }, .price = 1 }};
    var steps: [4]s.Step = @splat(.{ .menu = 42 });
    var output: [1]s.Alternative = undefined;
    var problem = s.Observation{ .allowed = &.{ 3, 5 }, .goal = .full_menu };
    const none = try problem.plans(3, &probes, 1, 1, &steps, output[0..0]);
    try equal(1, none.checked);
    try equal(0, none.alternatives.len);
    try equal(1, none.visited);
    for (steps) |step| try std.testing.expectEqualDeep(s.Step{ .menu = 42 }, step);
    problem.goal = .one;
    const all = try problem.plans(3, &probes, 1, 2, &steps, &output);
    try equal(.exact, all.status());
    try equal(s.Alternative{ .probes = 0, .cost = 0 }, all.alternatives[0]);
    for (steps) |step| try std.testing.expectEqualDeep(s.Step{ .menu = 42 }, step);
    const incomplete = [_]s.Probe{.{ .outcomes = &.{1}, .price = 1 }};
    try expectError(error.InvalidProbe, problem.plans(3, &incomplete, 1, 1, &steps, &output));
    try expectError(error.InsufficientSpace, problem.plans(3, &probes, 1, 1, steps[0..3], &output));
}

test "§7.3 a world without actions rules out every probe policy before indexing" {
    var actions = [_]u64{ 1, 2, 4, 8 };
    const probes = [_]s.Probe{
        .{ .outcomes = &.{ 3, 12 }, .price = 1 },
        .{ .outcomes = &.{ 5, 10 }, .price = 1 },
    };
    var steps: [16]s.Step = @splat(.{ .menu = 42 });
    var output: [1]s.Alternative = undefined;
    for (&actions) |*row| {
        const prior = row.*;
        row.* = 0;
        for ([_]s.Goal{ .one, .full_menu }) |goal| {
            const obs = s.Observation{ .allowed = &actions, .goal = goal };
            const none = try obs.plans(15, &probes, 2, 4, &steps, &output);
            try equal(.exact, none.status());
            try equal(0, none.alternatives.len);
            try equal(1, none.visited);
            for (steps) |step| try std.testing.expectEqualDeep(s.Step{ .menu = 42 }, step);
        }
        row.* = prior;
    }
}

test "§7.3 unaffordable and impossible plans rule out whole blocks of probe sets" {
    const problem = s.Observation{ .allowed = &.{ 3, 5 }, .goal = .full_menu };
    var probes: [63]s.Probe = @splat(.{ .outcomes = &.{ 1, 2 }, .price = 1 });
    var steps: [8]s.Step = undefined;
    var output: [1]s.Alternative = undefined;
    for ([_]usize{ 20, 63 }) |n| {
        const all = try problem.plans(3, probes[0..n], 0, bit(n), &steps, &output);
        try equal(.exact, all.status());
        try equal(bit(n), all.checked);
        try equal(0, all.alternatives.len);
        try expect(all.visited <= 2 * n);
        const affordable = probes[n - 1];
        probes[n - 1].price = 0;
        @memset(&steps, .{ .menu = 42 });
        const sole = try problem.plans(3, probes[0..n], 0, bit(n), &steps, &output);
        try equal(.exact, sole.status());
        try equal(s.Alternative{ .probes = bit(n - 1), .cost = 0 }, sole.alternatives[0]);
        try equal(2, sole.visited);
        for (steps) |step| try std.testing.expectEqualDeep(s.Step{ .menu = 42 }, step);
        probes[n - 1] = affordable;
    }
    const three = s.Observation{ .allowed = &.{ 1, 2, 4 }, .goal = .full_menu };
    @memset(&probes, .{ .outcomes = &.{ 1, 6 }, .price = 0 });
    for ([_]u64{ bit(62) - 3, bit(63) }) |limit| {
        const none = try three.plans(7, &probes, 0, limit, &steps, &output);
        try equal(limit, none.checked);
        try equal(0, none.alternatives.len);
        try expect(none.visited <= 2);
    }
    @memset(&probes, .{ .outcomes = &.{ 1, 2, 3 }, .price = 0 });
    for ([_]usize{ 0, 62 }) |index| {
        const blind = probes[index];
        probes[index] = .{ .outcomes = &.{ 1, 2 }, .price = 0 };
        const sole = try problem.plans(3, &probes, 0, bit(63), &steps, &output);
        try equal(.exact, sole.status());
        try expect(sole.visited <= 2 * probes.len);
        try equal(1, sole.alternatives.len);
        try equal(s.Alternative{ .probes = bit(index), .cost = 0 }, sole.alternatives[0]);
        probes[index] = blind;
    }
}

test "§7.3 the only sufficient pair can lie anywhere among 63 probes" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4 }, .goal = .full_menu };
    var steps: [8]s.Step = undefined;
    var output: [1]s.Alternative = undefined;
    for ([_]usize{ 12, 63 }) |n| for ([_][2]usize{
        .{ 0, 1 }, .{ 0, n - 1 }, .{ n / 2, n - 1 }, .{ n - 2, n - 1 },
    }) |pair| {
        var probes: [63]s.Probe = @splat(.{ .outcomes = &.{ 1, 6 }, .price = 5 });
        probes[pair[0]] = .{ .outcomes = &.{ 1, 6 }, .price = 2 };
        probes[pair[1]] = .{ .outcomes = &.{ 2, 5 }, .price = 3 };
        const mask = bit(pair[0]) | bit(pair[1]);
        for ([_]u64{ mask, bit(n) }, [_]u64{ 5, 4 }) |limit, ceiling| {
            @memset(&steps, .{ .menu = 42 });
            const none = try problem.plans(7, probes[0..n], ceiling, limit, &steps, &output);
            try equal(limit, none.checked);
            try equal(0, none.alternatives.len);
            try equal(1, none.visited);
            for (steps) |step| try std.testing.expectEqualDeep(s.Step{ .menu = 42 }, step);
        }
        const sole = try problem.plans(7, probes[0..n], 5, bit(n), &steps, &output);
        try equal(.exact, sole.status());
        try expect(sole.visited <= 4 * n);
        try equal(1, sole.alternatives.len);
        try equal(s.Alternative{ .probes = mask, .cost = 5 }, sole.alternatives[0]);
        const blocked = try problem.plans(7, probes[0..n], 5, bit(n), &steps, output[0..0]);
        try equal(mask, blocked.checked);
        try equal(.partial, blocked.status());
        try equal(0, blocked.alternatives.len);
    };
}

test "§7.3 overlapping pairs exclude expensive probes and preserve the numeric prefix" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4 }, .goal = .full_menu };
    const cheap = [_]s.Probe{
        .{ .outcomes = &.{ 1, 6 }, .price = 1 },
        .{ .outcomes = &.{ 2, 5 }, .price = 1 },
        .{ .outcomes = &.{ 4, 3 }, .price = 1 },
    };
    const pairs = [_]u64{ 3, 5, 6 };
    var steps: [8]s.Step = undefined;
    var output: [pairs.len]s.Alternative = undefined;
    for ([_]usize{ 20, 63 }) |n| for ([_]usize{ 0, n - cheap.len }) |start| {
        var probes: [63]s.Probe = @splat(.{ .outcomes = &.{ 1, 6 }, .price = 2 });
        @memcpy(probes[start..][0..cheap.len], &cheap);
        for ([_]usize{ 3, 2, 1, 0 }) |cap| {
            const plans = try problem.plans(7, probes[0..n], 2, bit(n), &steps, output[0..cap]);
            try expect(plans.visited <= 4 * n);
            try equal(if (cap == pairs.len) bit(n) else pairs[cap] * bit(start), plans.checked);
            try equal(cap, plans.alternatives.len);
            for (plans.alternatives, pairs[0..cap]) |choice, pair| {
                try equal(s.Alternative{ .probes = pair * bit(start), .cost = 2 }, choice);
            }
        }
    };
}

test "§7.3 interchangeable probes keep distinct choices without searching redundant combinations" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4, 8 }, .goal = .full_menu };
    const pairs = [_]u64{ 5, 6, 9, 10 };
    var probes: [63]s.Probe = @splat(.{ .outcomes = &.{ 1, 14 }, .price = 1 });
    @memset(probes[0..2], .{ .outcomes = &.{ 3, 12 }, .price = 1 });
    @memset(probes[2..4], .{ .outcomes = &.{ 5, 10 }, .price = 1 });
    var steps: [16]s.Step = undefined;
    var output: [2 * (probes.len - 2)]s.Alternative = undefined;
    var answers: [probes.len]u64 = @splat(2);
    answers[0] = 14;
    answers[1] = 1;
    for ([_]bool{ false, true }) |nested| {
        if (nested) for (probes[4..], 4..) |*probe, i| {
            probe.outcomes = answers[0..i];
        };
        for ([_]usize{ 16, probes.len }) |n| for ([_]usize{ 4, 3, 0 }) |cap| {
            const plans = try problem.plans(15, probes[0..n], 2, bit(n), &steps, output[0..cap]);
            try equal(if (cap == pairs.len) bit(n) else pairs[cap], plans.checked);
            try equal(cap, plans.alternatives.len);
            for (plans.alternatives, pairs[0..cap]) |choice, pair| {
                try equal(s.Alternative{ .probes = pair, .cost = 2 }, choice);
            }
            try expect(plans.visited <= n * n);
        };
    }

    probes[1] = .{ .outcomes = &.{ 12, 1, 3, 12 }, .price = 0 };
    @memset(probes[4..], .{ .outcomes = &.{ 10, 5, 4, 5 }, .price = 1 });
    for ([_]usize{ 1, 3, output.len - 1, output.len }) |cap| {
        const plans = try problem.plans(15, &probes, 2, bit(probes.len), &steps, output[0..cap]);
        const omitted = if (cap == output.len) bit(probes.len) else bit(2 + cap / 2) | bit(cap % 2);
        try equal(omitted, plans.checked);
        try equal(cap, plans.alternatives.len);
        var index: usize = 0;
        for ([_]usize{ 1, 0 }) |i| {
            var k = i;
            while (k < cap) : (k += 2) {
                try equal(
                    s.Alternative{ .probes = bit(2 + k / 2) | bit(i), .cost = 2 - i },
                    plans.alternatives[index],
                );
                index += 1;
            }
        }
    }
}

test "§7.3 interleaved substitutes enumerate every product in numeric order" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4, 8, 16, 32, 64 }, .goal = .full_menu };
    var answers: [6][2]u64 = undefined;
    var probes: [24]s.Probe = undefined;
    for (&answers, 0..) |*row, i| row.* = .{ bit(i), 127 ^ bit(i) };
    for (&probes, 0..) |*probe, i| probe.* = .{ .price = 1, .outcomes = &answers[i % 6] };
    var steps: [128]s.Step = undefined;
    var output: [4096]s.Alternative = undefined;
    const plans = try problem.plans(127, &probes, 6, bit(probes.len), &steps, &output);
    try equal(bit(probes.len), plans.checked);
    try equal(output.len, plans.alternatives.len);
    try expect(plans.visited <= probes.len * probes.len);
    var previous: u64 = 0;
    for (plans.alternatives) |choice| {
        try equal(6, choice.cost);
        try expect(choice.probes > previous);
        for (0..6) |i| try equal(1, @popCount(choice.probes & (0x41041 * bit(i))));
        previous = choice.probes;
    }
    var partial: [73]s.Alternative = undefined;
    const cut = output[partial.len].probes;
    for ([_]u64{ cut, cut + 1, bit(probes.len) }) |limit| {
        const prefix = try problem.plans(127, &probes, 6, limit, &steps, &partial);
        try equal(cut, prefix.checked);
        try std.testing.expectEqualSlices(
            s.Alternative,
            output[0..partial.len],
            prefix.alternatives,
        );
    }
}

test "§7.3 root exclusions reject combinations of incomparable probes" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4, 8, 16 }, .goal = .full_menu };
    const pairs = [_]u64{ 5, 6, 9, 10 };
    var probes: [63]s.Probe = undefined;
    @memset(probes[0..2], .{ .outcomes = &.{ 3, 4, 8, 16 }, .price = 8 });
    @memset(probes[2..4], .{ .outcomes = &.{ 5, 2, 8, 16 }, .price = 8 });
    var answers: [probes.len - 4][10]u64 = undefined;
    for (probes[4..], &answers, 0..) |*probe, *row, i| {
        row.* = .{ 3, 5, 8, 16, 6, 9, 10, 12, 17, 18 };
        for (row[4..], 0..) |*answer, j| {
            if (i & bit(j) == 0) answer.* = 3;
        }
        probe.* = .{ .outcomes = row, .price = 7 - @popCount(i) };
    }
    var steps: [32]s.Step = undefined;
    var output: [pairs.len]s.Alternative = undefined;
    for ([_]usize{ 16, probes.len }, [_]u64{ 15, 31 }) |n, active| {
        const plans = try problem.plans(active, probes[0..n], 16, bit(n), &steps, &output);
        try equal(bit(n), plans.checked);
        try equal(pairs.len, plans.alternatives.len);
        for (plans.alternatives, pairs) |choice, pair| {
            try equal(s.Alternative{ .probes = pair, .cost = 16 }, choice);
        }
        try expect(plans.visited <= n * n);
    }
}

test "§7.3 root exclusions reprice surviving sets and preserve the first omission" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4 }, .goal = .full_menu };
    const probes = [_]s.Probe{
        .{ .outcomes = &.{ 3, 4 }, .price = 2 },
        .{ .outcomes = &.{ 5, 2 }, .price = 2 },
        .{ .outcomes = &.{ 6, 1 }, .price = 4 },
        .{ .outcomes = &.{ 3, 5 }, .price = 1 },
    };
    var steps: [8]s.Step = undefined;
    var output: [4]s.Alternative = undefined;
    const plans = try problem.plans(7, &probes, 6, 16, &steps, &output);
    try equal(16, plans.checked);
    try std.testing.expectEqualSlices(s.Alternative, &.{
        .{ .probes = 3, .cost = 4 }, .{ .probes = 12, .cost = 5 },
        .{ .probes = 5, .cost = 6 }, .{ .probes = 6, .cost = 6 },
    }, plans.alternatives);
    const limited = try problem.plans(7, &probes, 6, 16, &steps, output[0..3]);
    try equal(12, limited.checked);
}

test "§7.3 cheaper policies that use extra probes do not replace minimal triples" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, .goal = .full_menu };
    const common = [_]u64{ 3, 5, 17, 1, 2, 4, 8, 16, 32, 64, 128 };
    var probes: [63]s.Probe = @splat(.{ .price = 1, .outcomes = &common });
    var answers: [probes.len - 6][common.len + 2]u64 = undefined;
    const left = [_]u64{ 6, 9, 10, 12, 18, 20, 24, 33 };
    const right = [_]u64{ 34, 36, 40, 48, 65, 66, 68, 72 };
    var output: [8]s.Alternative = undefined;
    var steps: [256]s.Step = undefined;
    for ([_][]const u64{ &.{ 85, 170 }, &.{ 51, 204 }, &.{ 15, 240 } }, 0..) |pair, i| {
        @memset(probes[2 * i ..][0..2], .{ .price = 1, .outcomes = pair });
    }
    for (&answers, 0..) |*row, i| row.* = common ++ [_]u64{ left[i % 8], right[i / 8] };
    const Variant = enum { repeated, distinct, priced };
    const variants = [_]Variant{ .repeated, .distinct, .priced };
    for ([_]usize{ 16, probes.len }) |n| for (variants) |variant| {
        const priced = variant == .priced;
        for (0..3) |j| probes[2 * j + 1].price = if (priced) @intCast(1 + bit(j)) else 1;
        for (probes[6..], &answers) |*probe, *row| {
            probe.outcomes = if (variant == .repeated) &common else row;
        }
        const max_cost: u64 = if (priced) 10 else 3;
        const plans = try problem.plans(255, probes[0..n], max_cost, bit(n), &steps, &output);
        try equal(bit(n), plans.checked);
        try equal(output.len, plans.alternatives.len);
        for (plans.alternatives, 0..) |choice, i| {
            const triple = bit(i & 1) | bit(2 + (i >> 1 & 1)) | bit(4 + (i >> 2));
            try equal(s.Alternative{ .probes = triple, .cost = if (priced) 3 + i else 3 }, choice);
        }
        try expect(plans.visited <= n * n);
        const best = try problem.policy(255, probes[0..n], bit(n) - 1, &steps);
        try equal(2, (try best.lookup(255)).probe.cost);
    };
    for (0..3) |j| probes[2 * j + 1].price = 2;
    var expanded: [7 + answers.len]s.Alternative = undefined;
    const cheaper = try problem.plans(255, &probes, 5, bit(probes.len), &steps, &expanded);
    try equal(.exact, cheaper.status());
    try equal(expanded.len, cheaper.alternatives.len);
    try expect(cheaper.visited <= probes.len * probes.len);
    try equal(s.Alternative{ .probes = 21, .cost = 3 }, expanded[0]);
    for (expanded[1..][0..answers.len], 6..) |choice, i| {
        try equal(s.Alternative{ .probes = 42 | bit(i), .cost = 3 }, choice);
    }
    for (expanded[1 + answers.len ..], [_]u64{ 22, 25, 37, 26, 38, 41 }, 0..) |choice, triple, i| {
        try equal(s.Alternative{ .probes = triple, .cost = 4 + i / 3 }, choice);
    }

    const shared = common ++ [_]u64{ 160, 192 };
    var rows: [probes.len - 7][shared.len + 2]u64 = undefined;
    for (&rows, 0..) |*row, i| row.* = shared ++ [_]u64{ left[i % 8], right[i / 8] };
    for ([_]usize{ 15, 21, probes.len }) |n| {
        for (probes[6 .. n - 1], rows[0 .. n - 7]) |*probe, *row| {
            probe.* = .{ .price = 2, .outcomes = row };
        }
        probes[n - 1] = .{ .price = 5, .outcomes = &shared };
        for ([_]usize{ n - 1, 6 }) |position| {
            std.mem.swap(s.Probe, &probes[n - 1], &probes[position]);
            const plans = try problem.plans(255, probes[0..n], 6, bit(n), &steps, &output);
            try equal(bit(n), plans.checked);
            try equal(output.len, plans.alternatives.len);
            for (plans.alternatives, [_]u64{ 21, 22, 25, 37, 26, 38, 41, 42 }) |choice, triple| {
                try equal(
                    s.Alternative{ .probes = triple, .cost = 3 + @popCount(triple & 42) },
                    choice,
                );
            }
            try expect(plans.visited <= n * n);
        }
    }
}

test "§7.3 each answer must fit the remaining price even when several probes serve each role" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 3, 4, 5, 6, 7 }, .goal = .full_menu };
    const singles = [_]u64{ 1, 2, 4, 8, 16, 32, 64 };
    var probes: [63]s.Probe = undefined;
    @memset(probes[0..2], .{ .price = 1, .outcomes = &(singles ++ [_]u64{ 15, 33 }) });
    @memset(probes[2..4], .{ .price = 1, .outcomes = &(singles ++ [_]u64{ 17, 33, 18 }) });
    @memset(probes[4..6], .{ .price = 1, .outcomes = &(singles ++ [_]u64{ 15, 17 }) });
    var answers: [probes.len - 6][singles.len + 6]u64 = undefined;
    var count: usize = 0;
    triples: for (0..4) |i| for (i + 1..5) |j| for (j + 1..6) |k| {
        for ([_]u64{ 14, 13, 11 }) |t| {
            answers[count] = singles ++ [_]u64{ 17, 33, t, 64 | bit(i), 64 | bit(j), 64 | bit(k) };
            probes[6 + count] = .{ .price = 1, .outcomes = &answers[count] };
            count += 1;
            if (count == answers.len) break :triples;
        }
    };
    try equal(answers.len, count);
    var steps: [128]s.Step = undefined;
    var output: [8]s.Alternative = undefined;
    for ([_]usize{ 16, probes.len }) |n| {
        const plans = try problem.plans(127, probes[0..n], 2, bit(n), &steps, &output);
        try equal(bit(n), plans.checked);
        try equal(output.len, plans.alternatives.len);
        for (plans.alternatives, [_]u64{ 21, 22, 25, 26, 37, 38, 41, 42 }) |choice, triple| {
            try equal(s.Alternative{ .probes = triple, .cost = 2 }, choice);
        }
        try expect(plans.visited <= n * n);
    }
}

test "§7.3 duplicating a conditional choice changes the output without repeating the search" {
    const singles = [_]u64{ 1, 2, 4, 8, 16, 32, 64, 128 };
    const problem = s.Observation{ .allowed = &singles, .goal = .full_menu };
    const pairs = [_]u64{ 9, 17, 18, 20, 24, 33, 34, 36, 40, 48, 65, 66 };
    var steps: [256]s.Step = undefined;
    var output: [2 * pairs.len]s.Alternative = undefined;
    var probes: [5 * (pairs.len / 2)]s.Probe = undefined;
    var answers: [probes.len][singles.len + pairs.len + 1]u64 = undefined;
    var visits: u64 = 0;
    for ([_]usize{ 3, 4, 5 }) |width| {
        const left: usize = if (width == 5) 2 else 1;
        const variants = left * (width - 1 - left);
        const n = width * (pairs.len / 2);
        for (probes[0..n], answers[0..n], 0..) |*probe, *row, i| {
            const pos = 2 * (i / width);
            const role = if (width == 5) (i % width + 1) / 2 else i % width;
            row[0..8].* = singles;
            if (role == 0) {
                row[8..12].* = .{ 3, 12, pairs[pos], pairs[pos + 1] };
                probe.* = .{ .price = 3, .outcomes = row[0..12] };
            } else {
                row[8] = if (role == 1) 7 else 14;
                var j: usize = 9;
                for (pairs, 0..) |pair, k| {
                    if (k == pos + @as(usize, @intFromBool(role != 1))) continue;
                    row[j] = pair;
                    j += 1;
                }
                if (width == 5 and i % width % 2 == 1) {
                    row[j] = 129;
                    j += 1;
                }
                probe.* = .{ .price = 2, .outcomes = row[0..j] };
            }
        }
        const count = variants * (pairs.len / 2);
        const plans = try problem.plans(255, probes[0..n], 5, bit(n), &steps, &output);
        try equal(bit(n), plans.checked);
        try equal(count, plans.alternatives.len);
        for (plans.alternatives, 0..) |choice, i| {
            const start = width * (i / variants);
            const right_bit = bit(start + 1 + left + i % variants / left);
            const expected = bit(start) | bit(start + 1 + i % left) | right_bit;
            try equal(s.Alternative{ .probes = expected, .cost = 5 }, choice);
        }
        if (width == 3) visits = plans.visited else try equal(visits, plans.visited);
        var partial: [output.len]s.Alternative = undefined;
        for (0..count) |cap| {
            const cut = output[cap].probes;
            const prefix = try problem.plans(
                255,
                probes[0..n],
                5,
                cut + 1,
                &steps,
                partial[0..cap],
            );
            try equal(cut, prefix.checked);
            try std.testing.expectEqualSlices(s.Alternative, output[0..cap], prefix.alternatives);
        }
    }
}

test "§7.3 affordable uses reached by a cheap probe do not erase a higher path price" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4 }, .goal = .full_menu };
    const probes = [_]s.Probe{
        .{ .price = 10, .outcomes = &.{ 1, 6 } },
        .{ .price = 11, .outcomes = &.{ 1, 6 } },
        .{ .price = 6, .outcomes = &.{ 2, 5 } },
        .{ .price = 7, .outcomes = &.{ 2, 5 } },
    };
    var steps: [8]s.Step = undefined;
    var output: [4]s.Alternative = undefined;
    for ([_]u64{ 16, 17, 18 }, [_]usize{ 1, 3, 4 }) |ceiling, count| {
        const plans = try problem.plans(7, &probes, ceiling, 16, &steps, &output);
        try equal(.exact, plans.status());
        try equal(count, plans.alternatives.len);
        const expected = [_]s.Alternative{
            .{ .probes = 5, .cost = 16 }, .{ .probes = 6, .cost = 17 },
            .{ .probes = 9, .cost = 17 }, .{ .probes = 10, .cost = 18 },
        };
        try std.testing.expectEqualSlices(s.Alternative, expected[0..count], plans.alternatives);
    }
}

fn checkDisjointPairSearchCount(
    problem: s.Observation,
    probes: *[62]s.Probe,
    outcomes: *[62][6]u64,
    expensive: s.Probe,
    nested: *[30]u64,
    n: usize,
) !void {
    var steps: [512]s.Step = undefined;
    var output: [31]s.Alternative = undefined;
    const plans = try problem.plans(511, probes[0..n], 2, bit(n), &steps, &output);
    try equal(.exact, plans.status());
    try equal(n / 2, plans.alternatives.len);
    for (plans.alternatives, 0..) |choice, i| {
        try equal(s.Alternative{ .probes = 3 * bit(2 * i), .cost = 2 }, choice);
    }
    try expect(plans.visited <= n * n);
    var repeated = probes.*;
    for (repeated[0..n], outcomes[0..n]) |*probe, *row| {
        row[5] = row[4];
        probe.outcomes = row;
    }
    var other: [output.len]s.Alternative = undefined;
    const duplicate = try problem.plans(511, repeated[0..n], 2, bit(n), &steps, &other);
    try std.testing.expectEqualDeep(plans, duplicate);
    for (outcomes[0..n], 0..) |*row, i| row[5] = row[0] | outcomes[i ^ 1][i % 2];
    const mixed = try problem.plans(511, repeated[0..n], 2, bit(n), &steps, &other);
    try equal(bit(n), mixed.checked);
    try std.testing.expectEqualSlices(s.Alternative, plans.alternatives, mixed.alternatives);
    try expect(mixed.visited <= n * n);
    var extended: [63]s.Probe = undefined;
    @memcpy(extended[0..n], probes[0..n]);
    extended[n] = expensive;
    const priced = try problem.plans(511, extended[0 .. n + 1], 2, bit(n + 1), &steps, &other);
    try equal(bit(n + 1), priced.checked);
    try expect(priced.visited <= (n + 1) * (n + 1));
    try std.testing.expectEqualSlices(s.Alternative, plans.alternatives, priced.alternatives);
    try compareFreeAnswers(probes[0..n]);
    try compareRepeatedWorld(probes[0..n]);
    extended[0].outcomes = nested;
    for (0..2) |_| {
        const redundant = try problem.plans(511, extended[0..n], 2, bit(n), &steps, &other);
        try equal(bit(n), redundant.checked);
        try expect(redundant.visited <= n * n);
        try std.testing.expectEqualSlices(
            s.Alternative,
            plans.alternatives,
            redundant.alternatives,
        );
        std.mem.swap(u64, &nested[4], &nested[nested.len - 1]);
    }
}

test "§7.3 disjoint pair search preserves solutions across redundant and mixed outcomes" {
    const problem = s.Observation{
        .allowed = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 },
        .goal = .full_menu,
    };
    var probes: [62]s.Probe = undefined;
    var outcomes: [probes.len][6]u64 = undefined;
    var count: usize = 0;
    for (0..128) |half| {
        if (@popCount(half) != 4) continue;
        for ([_]u64{ half, 255 ^ half }) |singles| {
            var remaining = singles;
            for (outcomes[count][0..4]) |*answer| {
                answer.* = bit(@ctz(remaining));
                remaining &= remaining - 1;
            }
            outcomes[count][4] = 511 ^ singles;
            probes[count] = .{ .outcomes = outcomes[count][0..5], .price = 1 };
            count += 1;
        }
        if (count == probes.len) break;
    }
    var pairs: [36]u64 = undefined;
    var nested: [30]u64 = undefined;
    @memcpy(nested[0..5], probes[0].outcomes);
    const unresolved = nested[4];
    var pair_count: usize = 0;
    var next: usize = 5;
    for (1..511) |mask| {
        if (@popCount(mask) == 2) {
            pairs[pair_count] = mask;
            pair_count += 1;
        }
        if (@popCount(mask) > 1 and mask & unresolved == mask and mask != unresolved) {
            nested[next] = mask;
            next += 1;
        }
    }
    try equal(pairs.len, pair_count);
    try equal(nested.len, next);
    const expensive = s.Probe{ .outcomes = &pairs, .price = 2 };
    for ([_]usize{ 16, probes.len }) |n| {
        try checkDisjointPairSearchCount(problem, &probes, &outcomes, expensive, &nested, n);
    }
    var singleton: [8][2]u64 = undefined;
    var adaptive: [9]s.Probe = undefined;
    for (&singleton, 0..) |*answers, i| {
        answers.* = .{ bit(i), 511 ^ bit(i) };
        adaptive[i] = .{ .outcomes = answers, .price = 1 };
    }
    adaptive[8] = expensive;
    var steps: [512]s.Step = undefined;
    var output: [probes.len / 2]s.Alternative = undefined;
    const possible = try problem.plans(511, &adaptive, 3, bit(adaptive.len), &steps, &output);
    try equal(.exact, possible.status());
    try equal(1, possible.alternatives.len);
    try equal(s.Alternative{ .probes = 511, .cost = 3 }, possible.alternatives[0]);
}

fn compareRepeatedWorld(pairs: []const s.Probe) !void {
    const problem = s.Observation{
        .allowed = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 9 },
        .goal = .full_menu,
    };
    var probes: [63]s.Probe = undefined;
    var rows: [62][5]u64 = undefined;
    var free: [63]u64 = undefined;
    for (pairs, 0..) |probe, i| {
        rows[i] = probe.outcomes[0..5].*;
        rows[i][4] |= 512;
        free[i + 1] = rows[i][4];
        probes[i + 1] = .{ .outcomes = &rows[i], .price = probe.price };
    }
    const n = pairs.len + 1;
    probes[0] = .{ .outcomes = free[0..n], .price = 0 };
    var steps: [1024]s.Step = undefined;
    var output: [31]s.Alternative = undefined;
    for ([_]u64{ 1023, 511, 767 }) |answer| {
        free[0] = answer;
        const plans = try problem.plans(1023, probes[0..n], 2, bit(n), &steps, &output);
        try equal(.exact, plans.status());
        try equal(pairs.len / 2, plans.alternatives.len);
        for (plans.alternatives, 0..) |choice, i| {
            try equal(s.Alternative{ .probes = 3 * bit(2 * i + 1), .cost = 2 }, choice);
        }
        try expect(plans.visited <= n * n);
    }
}

test "equal menus still need different observations after distinct answers" {
    const probes = [_]s.Probe{
        .{ .outcomes = &.{ 5, 2 }, .price = 2 },
        .{ .outcomes = &.{ 6, 1 }, .price = 3 },
    };
    var steps: [8]s.Step = undefined;
    var output: [3]s.Alternative = undefined;
    for ([_]s.Goal{ .one, .full_menu }) |goal| {
        const problem = s.Observation{ .allowed = &.{ 1, 1, 2 }, .goal = goal };
        const plans = try problem.plans(7, &probes, 5, 4, &steps, &output);
        try equal(.exact, plans.status());
        try std.testing.expectEqualSlices(
            s.Alternative,
            &.{.{ .probes = 3, .cost = 5 }},
            plans.alternatives,
        );
        const policy = try problem.policy(7, &probes, 3, &steps);
        try equal(1, (try policy.lookup(5)).probe.index);
        try equal(0, (try policy.lookup(6)).probe.index);
    }
}

fn compareFreeAnswers(pairs: []const s.Probe) !void {
    const problem = s.Observation{
        .allowed = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 },
        .goal = .full_menu,
    };
    var probes: [63]s.Probe = undefined;
    var rows: [62][5]u64 = undefined;
    var free: [64]u64 = undefined;
    free[0..2].* = .{ 512, 511 };
    for (pairs, 0..) |probe, i| {
        rows[i] = probe.outcomes[0..5].*;
        free[i + 2] = rows[i][4];
        rows[i][4] |= 512;
        probes[i] = .{ .price = probe.price, .outcomes = &rows[i] };
    }
    const n = pairs.len;
    var steps: [1024]s.Step = undefined;
    var output: [31]s.Alternative = undefined;
    var baseline: u64 = 0;
    for ([_]usize{ 2, n + 2, n + 2 }, 0..) |size, pass| {
        if (pass == 2) std.mem.reverse(u64, free[0..size]);
        probes[n] = .{ .price = 0, .outcomes = free[0..size] };
        const plans = try problem.plans(1023, probes[0 .. n + 1], 2, bit(n + 1), &steps, &output);
        try equal(bit(n + 1), plans.checked);
        try equal(n / 2, plans.alternatives.len);
        for (plans.alternatives, 0..) |choice, i| {
            try equal(s.Alternative{ .probes = bit(n) | (3 * bit(2 * i)), .cost = 2 }, choice);
        }
        if (pass == 0) baseline = plans.visited else try equal(baseline, plans.visited);
        try expect(plans.visited <= n * n);
    }
}

test "§7.3 every prefix, output limit and price agrees with the direct three-world alternatives" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4 }, .goal = .full_menu };
    const probes = [_]s.Probe{
        .{ .outcomes = &.{ 1, 6 }, .price = 4 },
        .{ .outcomes = &.{ 2, 5 }, .price = 2 },
        .{ .outcomes = &.{ 1, 6 }, .price = 0 },
        .{ .outcomes = &.{ 4, 3 }, .price = 2 },
        .{ .outcomes = &.{ 1, 2, 4 }, .price = 1 },
        .{ .outcomes = &.{ 3, 4, 7 }, .price = 0 },
    };
    const by_price = [_]s.Alternative{
        .{ .probes = 16, .cost = 1 }, .{ .probes = 6, .cost = 2 },
        .{ .probes = 12, .cost = 2 }, .{ .probes = 10, .cost = 4 },
        .{ .probes = 3, .cost = 6 },  .{ .probes = 9, .cost = 6 },
    };
    var steps: [8]s.Step = undefined;
    var output: [by_price.len]s.Alternative = undefined;
    const total: usize = 1 << probes.len;
    for (0..7) |ceiling| for (0..total + 2) |budget| for (0..output.len + 1) |cap| {
        const plans = try problem.plans(7, &probes, ceiling, budget, &steps, output[0..cap]);
        var checked: usize = 0;
        var count: usize = 0;
        scan: while (checked < @min(total, budget)) : (checked += 1) {
            for (by_price) |choice| {
                if (choice.probes != checked or choice.cost > ceiling) continue;
                if (count == cap) break :scan;
                count += 1;
            }
        }
        try equal(checked, plans.checked);
        try equal(total, plans.total);
        try expect(plans.visited <= @min(total, budget));
        try equal(count, plans.alternatives.len);
        var index: usize = 0;
        for (by_price) |choice| {
            if (choice.probes >= checked or choice.cost > ceiling) continue;
            try equal(choice, plans.alternatives[index]);
            index += 1;
        }
    };
}

test "§7.3 adaptive probes price the worst required path and retain the zero-probe solution" {
    var problem = s.Observation{ .allowed = &.{ 3, 5, 9, 17 }, .goal = .one };
    const probes = [_]s.Probe{
        .{ .outcomes = &.{ 3, 12 }, .price = 2 },
        .{ .outcomes = &.{ 13, 14 }, .price = 3 },
        .{ .outcomes = &.{ 7, 11 }, .price = 4 },
    };
    var steps: [16]s.Step = undefined;
    var output: [8]s.Alternative = undefined;
    const no_probe = try problem.plans(15, &probes, 0, 8, &steps, &output);
    try equal(1, no_probe.alternatives.len);
    try equal(0, no_probe.alternatives[0].probes);
    try equal(0, no_probe.alternatives[0].cost);
    problem.goal = .full_menu;
    const insufficient = try problem.plans(15, &probes, 5, 8, &steps, &output);
    try equal(0, insufficient.alternatives.len);
    const enough = try problem.plans(15, &probes, 6, 8, &steps, &output);
    try equal(1, enough.alternatives.len);
    try equal(7, enough.alternatives[0].probes);
    try equal(6, enough.alternatives[0].cost);
    for ([_]u32{ 0, 1 }) |price| {
        var uniform = probes;
        for (&uniform) |*probe| probe.price = price;
        const branching = try problem.plans(15, &uniform, 2 * price, 8, &steps, &output);
        try equal(.exact, branching.status());
        try equal(1, branching.alternatives.len);
        try equal(s.Alternative{ .probes = 7, .cost = 2 * price }, branching.alternatives[0]);
    }
    const root = try problem.derive(15, &probes, 7, &steps);
    try equal(0, root.probe.index);
    try equal(1, steps[3].probe.index);
    try equal(2, steps[12].probe.index);
    for (problem.allowed, 0..) |row, w| try equal(row, steps[@intCast(bit(w))].menu);
    const restricted = [_]s.Probe{.{ .outcomes = &.{ 1, 8 }, .price = 1 }};
    try expectError(error.InvalidProbe, problem.derive(15, &restricted, 1, &steps));
    try equal(1, (try problem.derive(9, &restricted, 1, &steps)).probe.cost);
    try equal(.impossible, steps[2]);
    try equal(3, steps[1].menu);
    try equal(17, steps[8].menu);
    problem.allowed = &.{ 0, 3, 3, 3 };
    try equal(1, (try problem.decide(15)).conflict);
    try equal(.impossible, try problem.derive(15, &probes, 7, &steps));
}

fn signals(allowed: []const u64, goal: s.Goal) !usize {
    const problem = s.Observation{ .allowed = allowed, .goal = goal };
    var min: usize = 7;
    var partitions: usize = 0;
    next: for (0..46656) |id| {
        var blocks: [6]u64 = @splat(0);
        var labels = id;
        var n: usize = 0;
        for (0..6) |w| {
            const label = labels % 6;
            labels /= 6;
            if (label > n) continue :next;
            if (label == n) n += 1;
            blocks[label] |= bit(w);
        }
        partitions += 1;
        for (blocks[0..n]) |worlds| {
            if (try problem.decide(worlds) == .conflict) continue :next;
        }
        min = @min(min, n);
    }
    try equal(203, partitions);
    return min;
}

test "E3 six worlds separate choice, four-label cover, full menus and unique rectangles" {
    var rows: [6]u64 = undefined;
    for (&rows, 0..) |*row, i| row.* = 63 ^ bit(i);
    try equal(2, try signals(&rows, .one));
    try equal(6, try signals(&rows, .full_menu));
    for (0..256) |family| {
        if (@popCount(family) != 6) continue;
        var comparable = false;
        for (0..8) |x| for (0..8) |y| {
            if (family & bit(x) == 0 or family & bit(y) == 0) continue;
            if (x != y and x & y == x) comparable = true;
        };
        try expect(comparable);
    }
    const labels = [_]u8{ 3, 5, 9, 6, 10, 12 };
    const problem = s.Observation{ .allowed = &rows, .goal = .one };
    var menus: [4]u64 = undefined;
    for (&menus, 0..) |*menu, label| {
        var worlds: u64 = 0;
        for (labels, 0..) |code, w| {
            if (code & bit(label) != 0) worlds |= bit(w);
        }
        menu.* = (try problem.decide(worlds)).menu;
        try equal(63 ^ worlds, menu.*);
    }
    var paths: usize = 0;
    var legal: usize = 0;
    for (labels, 0..) |world, w| {
        var covered: u64 = 0;
        for (menus, 0..) |menu, label| {
            if (world & bit(label) == 0) continue;
            paths += @popCount(menu);
            covered |= menu;
        }
        try equal(rows[w], covered);
        legal += @popCount(covered);
    }
    try equal(30, legal);
    try equal(36, paths);
    for (1..64) |subset| {
        var sum: u64 = 0;
        for (rows, 0..) |row, i| if (subset & bit(i) != 0) {
            sum ^= row;
        };
        try expect(sum != 0);
    }
}

test "E3 preferred item or fallback with one early or late membership read" {
    var rows: [8]u64 = undefined;
    for (&rows, 0..) |*row, w| row.* = if (w / 2 & bit(w % 2) != 0) 2 else 1;
    const problem = s.Observation{ .allowed = &rows, .goal = .one };
    var best: [2]usize = @splat(0);
    for (0..2) |late| {
        for (0..2) |probe| {
            var blocks: [4]u64 = @splat(0);
            for (0..8) |w| {
                const requested = w % 2;
                const read = if (late == 1) requested else probe;
                const answer: usize = @intFromBool(w / 2 & bit(read) != 0);
                blocks[2 * requested + answer] |= bit(w);
            }
            var all = true;
            for (blocks) |worlds| {
                if (try problem.decide(worlds) == .conflict) all = false;
            }
            try equal(late == 1, all);
            for (0..16) |decoder| {
                var correct: usize = 0;
                for (blocks, 0..) |worlds, observation| {
                    const decision: u64 = if (decoder & bit(observation) != 0) 2 else 1;
                    for (rows, 0..) |truth, w| {
                        if (worlds & bit(w) != 0 and decision == truth) correct += 1;
                    }
                }
                best[late] = @max(best[late], correct);
            }
        }
    }
    try equal(6, best[0]);
    try equal(8, best[1]);
}

test "§7.3 mandatory free observations preserve exclusions and independent branches" {
    var scratch: [4096]s.Step = undefined;
    var output: [10]s.Alternative = undefined;
    const fork = s.Observation{ .allowed = &.{ 1, 2, 4, 8 }, .goal = .full_menu };
    const policy = try fork.plans(15, &.{
        .{ .price = 0, .outcomes = &.{ 3, 12 } },
        .{ .price = 1, .outcomes = &.{ 1, 2, 12 } },
        .{ .price = 1, .outcomes = &.{ 3, 4, 8 } },
    }, 1, 8, &scratch, &output);
    try std.testing.expectEqualSlices(
        s.Alternative,
        &.{.{ .probes = 7, .cost = 1 }},
        policy.alternatives,
    );

    const problem = s.Observation{
        .allowed = &.{ 1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 1, 2 },
        .goal = .one,
    };
    var halves: [22]u64 = undefined;
    var count: usize = 0;
    for (1..128) |x| {
        if (@popCount(x) != 4) continue;
        halves[count..][0..2].* = .{ 255 ^ x, x };
        count += 2;
        if (count == halves.len) break;
    }
    var probes: [23]s.Probe = undefined;
    var rows: [probes.len][24]u64 = undefined;
    probes[0] = .{ .price = 0, .outcomes = &.{ 1023, 1024, 2048 } };
    for ([_]usize{ 3, 7, 10 }) |pairs| {
        const n = 3 + 2 * pairs;
        for ([_]u64{ 256, 512 }, 1..) |single, i| {
            rows[i][0..2].* = .{ 1023 ^ single, 3072 };
            for (halves[0 .. n - 1], 2..) |x, j| rows[i][j] = x | single;
            probes[i] = .{ .price = 1, .outcomes = rows[i][0 .. n + 1] };
        }
        for (halves[0 .. 2 * pairs], 3..) |x, i| {
            rows[i][0..4].* = .{ x | 256, x | 512, 255, 3072 };
            probes[i] = .{ .price = 2, .outcomes = rows[i][0..4] };
        }
        const base = try problem.plans(1023, probes[1..n], 5, bit(n - 1), &scratch, &output);
        try equal(pairs, base.alternatives.len);
        const extended = try problem.plans(4095, probes[0..n], 5, bit(n), &scratch, &output);
        try equal(bit(n), extended.checked);
        try equal(pairs, extended.alternatives.len);
        for (extended.alternatives, 0..) |answer, i| {
            try equal(s.Alternative{ .probes = 1 | (3 * bit(3 + 2 * i)), .cost = 4 }, answer);
        }
        try expect(extended.visited <= 2 * base.visited);
    }
}

test "§7.3 reduced worlds clear only the steps used for search" {
    var steps: [1024]s.Step = undefined;
    var output: [1]s.Alternative = undefined;
    for (4..11) |n| {
        const worlds = bit(n) - 1;
        var allowed: [10]u64 = @splat(1);
        allowed[0] = 2;
        allowed[1] = 4;
        const problem = s.Observation{ .allowed = allowed[0..n], .goal = .full_menu };
        var answers: [257]u64 = undefined;
        answers[0..2].* = .{ 1, worlds ^ 1 };
        for (answers[2..n], 2..) |*answer, i| answer.* = 2 | bit(i);
        const all = 1 + (@as(usize, 1) << @intCast(n - 2));
        for ([_]usize{ 2, n, all }) |len| {
            if (len == all) {
                for (answers[2..len], 1..) |*answer, i| answer.* = 2 | (i << 2);
                std.mem.reverse(u64, answers[0..len]);
            }
            const probes = [_]s.Probe{
                .{ .outcomes = answers[0..len], .price = 1 },
                .{ .outcomes = &.{ 2, worlds ^ 2 }, .price = 1 },
            };
            @memset(&steps, .{ .menu = 42 });
            const result = try problem.plans(worlds, &probes, 2, 4, &steps, &output);
            try equal(1, result.alternatives.len);
            try equal(3, result.alternatives[0].probes);
            try equal(2, result.alternatives[0].cost);
            try equal(.impossible, steps[0]);
            for (steps[8..]) |step| try std.testing.expectEqualDeep(s.Step{ .menu = 42 }, step);
        }
    }
}

test "§7.3 renumbering worlds preserves exclusions between sibling choices" {
    var allowed = [_]u64{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const problem = s.Observation{ .allowed = &allowed, .goal = .full_menu };
    var split = [_]u64{ 15, 240 };
    var rows = [_][5]u64{
        .{ 19, 12, 32, 64, 128 },
        .{ 17, 14, 32, 64, 128 },
        .{ 4, 27, 32, 64, 128 },
        .{ 21, 10, 32, 64, 128 },
        .{ 2, 29, 32, 64, 128 },
    };
    var probes: [6]s.Probe = undefined;
    probes[0] = .{ .price = 0, .outcomes = &split };
    for (probes[1..], &rows, [_]u32{ 7, 5, 5, 7, 5 }) |*probe, *row, price| {
        probe.* = .{ .price = price, .outcomes = row };
    }
    var steps: [256]s.Step = undefined;
    var output: [4]s.Alternative = undefined;
    var baseline: ?u64 = null;
    for (0..8) |_| {
        const plans = try problem.plans(255, &probes, 13, 64, &steps, &output);
        try equal(64, plans.checked);
        try equal(4, plans.alternatives.len);
        for (plans.alternatives, [_]u64{ 15, 43, 53, 57 }) |plan, mask| {
            try equal(s.Alternative{ .probes = mask, .cost = 12 }, plan);
        }
        if (baseline) |calls| try equal(calls, plans.visited);
        baseline = plans.visited;
        std.mem.rotate(u64, &allowed, 1);
        for (&split) |*x| x.* = (x.* >> 1) | ((x.* & 1) << 7);
        for (&rows) |*row| {
            for (row) |*x| x.* = (x.* >> 1) | ((x.* & 1) << 7);
        }
    }
}

fn checkExtendedDischarge(
    problem: s.Observation,
    probes: *[31]s.Probe,
    n: usize,
    parity: usize,
    steps: *[1024]s.Step,
) !void {
    probes[0] = .{ .price = 0, .outcomes = &.{ 255, 256, 512 } };
    probes[n] = .{ .price = 1, .outcomes = &.{ 255, 768 } };
    var extended: [30]s.Alternative = undefined;
    for ([_]u32{ 13, 14 }) |price| {
        probes[n + 1] = .{
            .price = price,
            .outcomes = &.{ 257, 2, 4, 8, 16, 32, 64, 128, 512 },
        };
        const result = try problem.plans(
            1023,
            probes[0 .. n + 2],
            14,
            bit(n + 2),
            steps,
            &extended,
        );
        try equal(bit(n + 2), result.checked);
        try equal(4 * parity + (15 - price), result.alternatives.len);
        try equal(
            s.Alternative{ .probes = 1 | bit(n + 1), .cost = price },
            extended[4 * parity],
        );
        if (price == 13) {
            try equal(
                s.Alternative{ .probes = bit(n) | bit(n + 1), .cost = 14 },
                extended[4 * parity + 1],
            );
        }
        try expect(result.visited <= 3 * n);
    }
}

test "§7.3 only a complete answer can discharge another branch" {
    var steps: [1024]s.Step = undefined;
    var output: [14]s.Alternative = undefined;
    const split = s.Observation{ .allowed = &.{ 1, 2, 3, 4, 5, 6, 7 }, .goal = .full_menu };
    const required = try split.plans(127, &.{
        .{ .price = 0, .outcomes = &.{ 15, 112 } },
        .{ .price = 1, .outcomes = &.{ 17, 98, 4, 8 } },
        .{ .price = 1, .outcomes = &.{ 63, 64 } },
    }, 2, 8, &steps, &output);
    try std.testing.expectEqualSlices(
        s.Alternative,
        &.{.{ .probes = 7, .cost = 2 }},
        required.alternatives,
    );

    const problem = s.Observation{
        .allowed = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 },
        .goal = .full_menu,
    };
    var probes: [31]s.Probe = undefined;
    var rows: [probes.len][5]u64 = undefined;
    for (1..8) |parity| {
        var half: u64 = 0;
        for (0..8) |w| {
            if (@popCount(w & parity) % 2 == 1) half |= bit(w);
        }
        const first = 1 + 4 * (parity - 1);
        rows[first][0..3].* = .{ half, 511 ^ half, 512 };
        probes[first] = .{ .price = 7, .outcomes = rows[first][0..3] };
        for ([_]u64{ half, half, 255 ^ half }, [_]u32{ 5, 6, 5 }, first + 1..) |part, price, i| {
            var rest = part;
            for (rows[i][0..3]) |*x| {
                x.* = rest & -%rest;
                rest &= rest - 1;
            }
            rows[i][3..5].* = .{ 255 ^ part ^ rest, 512 };
            for (&rows[i]) |*x| {
                if (x.* & 1 != 0) x.* |= 256;
            }
            probes[i] = .{ .price = price, .outcomes = &rows[i] };
        }
        if (parity < 2) continue;
        const n = first + 4;
        for ([_][]const u64{ &.{ 255, 256, 512 }, &.{ 255, 768 }, &.{ 768, 255 } }) |answers| {
            probes[0] = .{ .price = 0, .outcomes = answers };
            const plans = try problem.plans(1023, probes[0..n], 13, bit(n), &steps, &output);
            try equal(bit(n), plans.checked);
            try equal(2 * parity, plans.alternatives.len);
            for (plans.alternatives, 0..) |plan, i| {
                const mask: u64 = if (i < parity) 11 else 13;
                try equal(1 | mask * bit(1 + 4 * (i % parity)), plan.probes);
                try equal(12 + i / parity, plan.cost);
            }
            try expect(plans.visited <= 2 * n);
        }
        try checkExtendedDischarge(problem, &probes, n, parity, &steps);
    }
}

test "§7.3 permuting a resolved answer cannot displace an unresolved sibling" {
    const problem = s.Observation{ .allowed = &.{ 1, 2, 4, 8, 16, 33, 65, 129 }, .goal = .one };
    var probes = [_]s.Probe{
        undefined,
        .{ .price = 2, .outcomes = &.{ 23, 56, 192 } },
        .{ .price = 3, .outcomes = &.{ 18, 45, 208 } },
        .{ .price = 3, .outcomes = &.{ 17, 46, 192 } },
        .{ .price = 2, .outcomes = &.{ 25, 38, 192 } },
        .{ .price = 4, .outcomes = &.{ 30, 33, 192 } },
        .{ .price = 1, .outcomes = &.{ 31, 32, 208 } },
    };
    var steps: [256]s.Step = undefined;
    var output: [2]s.Alternative = undefined;
    var baseline: ?u64 = null;
    for ([_][3]u64{
        .{ 15, 48, 225 }, .{ 15, 225, 48 }, .{ 48, 15, 225 },
        .{ 48, 225, 15 }, .{ 225, 15, 48 }, .{ 225, 48, 15 },
    }) |answers| {
        probes[0] = .{ .price = 0, .outcomes = &answers };
        const plans = try problem.plans(255, &probes, 5, 128, &steps, &output);
        try equal(128, plans.checked);
        try std.testing.expectEqualSlices(
            s.Alternative,
            &.{ .{ .probes = 23, .cost = 5 }, .{ .probes = 29, .cost = 5 } },
            plans.alternatives,
        );
        if (baseline) |calls| try equal(calls, plans.visited);
        baseline = plans.visited;
    }
}

test "§7.3 repeated projections preserve both continuations of a free split" {
    const allowed = [_]u64{ 1, 2, 4, 8 } ++ @as([8]u64, @splat(1));
    const problem = s.Observation{ .allowed = &allowed, .goal = .full_menu };
    var split: [257]u64 = undefined;
    var right: [258]u64 = undefined;
    split[0] = 3;
    right[0..2].* = .{ 4, 8 };
    for (0..256) |i| {
        split[i + 1] = 12 | (i << 4);
        right[i + 2] = 3 | (i << 4);
    }
    var steps: [16]s.Step = undefined;
    var output: [1]s.Alternative = undefined;
    for ([_]usize{ 1, 17, 256 }) |n| {
        var probes = [_]s.Probe{
            .{ .price = 0, .outcomes = split[0 .. n + 1] },
            .{ .price = 1, .outcomes = &.{ 1, 2, 12 } },
            .{ .price = 1, .outcomes = right[0 .. n + 2] },
        };
        for (0..probes.len) |_| {
            const plans = try problem.plans(15, &probes, 1, 8, &steps, &output);
            try equal(8, plans.checked);
            try std.testing.expectEqualSlices(
                s.Alternative,
                &.{.{ .probes = 7, .cost = 1 }},
                plans.alternatives,
            );
            std.mem.rotate(s.Probe, &probes, 1);
        }
    }
}

test "§7.3 companion probes must fit their own split including later decisions" {
    const nested = s.Observation{ .allowed = &.{ 1, 2, 4, 8, 16, 32 }, .goal = .full_menu };
    var steps: [4096]s.Step = undefined;
    var output: [19]s.Alternative = undefined;
    const later = try nested.plans(63, &.{
        .{ .price = 0, .outcomes = &.{ 15, 16, 32 } },
        .{ .price = 1, .outcomes = &.{ 3, 12, 48 } },
        .{ .price = 2, .outcomes = &.{ 1, 2, 12, 48 } },
        .{ .price = 2, .outcomes = &.{ 3, 4, 8, 48 } },
    }, 3, 16, &steps, &output);
    const later_expected = [_]s.Alternative{.{ .probes = 15, .cost = 3 }};
    try std.testing.expectEqualSlices(s.Alternative, &later_expected, later.alternatives);

    const forced = try nested.plans(63, &.{
        .{ .price = 0, .outcomes = &.{ 15, 48 } },
        .{ .price = 1, .outcomes = &.{ 3, 12, 48 } },
        .{ .price = 2, .outcomes = &.{ 1, 2, 12, 48 } },
        .{ .price = 2, .outcomes = &.{ 3, 4, 8, 48 } },
        .{ .price = 3, .outcomes = &.{ 15, 16, 32 } },
    }, 3, 32, &steps, &output);
    const forced_expected = [_]s.Alternative{.{ .probes = 31, .cost = 3 }};
    try std.testing.expectEqualSlices(s.Alternative, &forced_expected, forced.alternatives);

    const problem = s.Observation{
        .allowed = &.{ 1, 1, 1, 1, 1, 1, 1, 1, 2, 4, 8, 16 },
        .goal = .one,
    };
    var probes: [21]s.Probe = undefined;
    probes[0..4].* = .{
        .{ .price = 17, .outcomes = &.{ 511, 512, 1024, 2048 } },
        .{ .price = 17, .outcomes = &.{ 767, 256, 1024, 2048 } },
        .{ .price = 9, .outcomes = &.{ 3583, 512 } },
        .{ .price = 9, .outcomes = &.{ 3839, 256 } },
    };
    var rows: [probes.len][2]u64 = undefined;
    var n: usize = 4;
    for (1..128) |half| {
        if (@popCount(half) != 4) continue;
        for ([_]u64{ half, 255 ^ half }) |part| {
            rows[n] = .{ 3840 | part, 255 ^ part };
            probes[n] = .{ .price = 6, .outcomes = &rows[n] };
            n += 1;
        }
        if (n != 12 and n != 20) continue;
        probes[n] = .{ .price = 21, .outcomes = &.{ 511, 767, 1024, 2048 } };
        for ([_]u64{ bit(n) + 8, bit(n + 1) }) |limit| {
            const plans = try problem.plans(4095, probes[0 .. n + 1], 30, limit, &steps, &output);
            try equal(limit, plans.checked);
            const extra: usize = @intFromBool(limit == bit(n + 1));
            try equal(n - 2 + extra, plans.alternatives.len);
            try equal(s.Alternative{ .probes = 6, .cost = 26 }, output[0]);
            try equal(s.Alternative{ .probes = 9, .cost = 26 }, output[1]);
            for (output[2 .. n - 2], 0..) |plan, i| {
                const pair = 3 * bit(4 + 2 * (i / 2));
                try equal(s.Alternative{ .probes = pair | bit(i % 2), .cost = 29 }, plan);
            }
            if (limit == bit(n + 1)) {
                try equal(s.Alternative{ .probes = bit(n) | 12, .cost = 30 }, output[n - 2]);
            }
            try expect(plans.visited <= 2 * n);
        }
        if (n == 20) break;
    }
}

test "§7.3 wide splits keep the same plan in either answer order" {
    var allowed: [10]u64 = undefined;
    var pair: [9]u64 = undefined;
    var answers: [256]u64 = undefined;
    var steps: [1024]s.Step = undefined;
    var output: [1]s.Alternative = undefined;
    for (8..11) |n| {
        const worlds = bit(n) - 1;
        for (0..n) |i| allowed[i] = bit(i);
        const problem = s.Observation{ .allowed = allowed[0..n], .goal = .full_menu };
        pair[0] = 3;
        for (2..n) |i| pair[i - 1] = bit(i);
        var count: usize = 0;
        for (1..@as(usize, @intCast(worlds))) |answer| {
            if (answer & 3 == 3 or @popCount(answer) != n / 2) continue;
            answers[count] = answer;
            count += 1;
        }
        var probes: [63]s.Probe = @splat(.{ .price = 3, .outcomes = &.{worlds} });
        probes[0] = .{ .price = 1, .outcomes = answers[0..count] };
        probes[62] = .{ .price = 1, .outcomes = pair[0 .. n - 1] };
        for (0..2) |_| {
            const result = try problem.plans(worlds, &probes, 2, bit(63), &steps, &output);
            try equal(bit(63), result.checked);
            try std.testing.expectEqualSlices(
                s.Alternative,
                &.{.{ .probes = 1 | bit(62), .cost = 2 }},
                result.alternatives,
            );
            std.mem.reverse(u64, answers[0..count]);
        }
    }
}

test "§7.3 a free follow-up still determines the first omitted minimum" {
    const problem = s.Observation{ .allowed = &.{ 7, 8, 11, 13, 11, 7 }, .goal = .one };
    const probes = [_]s.Probe{
        .{ .price = 0, .outcomes = &.{ 61, 7, 12, 19, 62 } },
        .{ .price = 1, .outcomes = &.{ 35, 29, 4, 56, 57 } },
        .{ .price = 0, .outcomes = &.{ 54, 29 } },
        .{ .price = 0, .outcomes = &.{ 15, 52, 61, 30, 27 } },
        .{ .price = 2, .outcomes = &.{ 50, 61, 26, 60 } },
        .{ .price = 2, .outcomes = &.{ 11, 53, 12, 60 } },
    };
    var steps: [64]s.Step = undefined;
    var output: [3]s.Alternative = undefined;
    const result = try problem.plans(63, &probes, 2, 64, &steps, &output);
    try equal(49, result.checked);
    try std.testing.expectEqualSlices(s.Alternative, &.{
        .{ .probes = 12, .cost = 0 },
        .{ .probes = 24, .cost = 2 },
        .{ .probes = 36, .cost = 2 },
    }, result.alternatives);
}
