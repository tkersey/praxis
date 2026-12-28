const d = @import("praxis_data");
const Round = @import("law").context.Round;
const s = @import("strategy.zig");
const Limits = d.DerivationLimits;
const first: s.Actor = @fromBackingInt(0);
const second: s.Actor = @fromBackingInt(1);

pub const Result = struct { total: u8, winners: u64 };
pub const Pair = struct { a: d.context.LocalChoice, b: d.context.LocalChoice };

fn node(index: usize) s.NodeId {
    return @fromBackingInt(@intCast(index));
}

const zero = [_]s.NodeId{ node(0), node(1) };
const one = [_]s.NodeId{ node(1), node(0) };

const Scratch = struct {
    moves: [6]s.Move,
    nodes: [15]s.Node,
    branches: [4][2]s.NodeId,
    worlds: [4]s.NodeId,
    bindings: [6]s.Binding,
    evidence: [15]s.Evidence,
    programs: [64]s.Verdict,

    fn work(self: *Scratch) s.Workspace {
        return .{ .bindings = &self.bindings, .nodes = &self.evidence };
    }

    fn lower(self: *Scratch, source: Round, limits: *Limits) !s.Game {
        const count: usize = @popCount(source.worlds);
        if (count == 0) return error.EmptyDomain;
        const n = 3 + 3 * count;
        const early = source.disclosure == .early;
        const move_count: usize = if (early) 6 else 4;
        const moves = self.moves[0..move_count];
        if (n > limits.max_states or 7 * count > limits.max_edges) return error.Exhausted;
        if (@sizeOf(Scratch) > limits.max_frontier_bytes) return error.Exhausted;
        try limits.charge(moves.len + n + 7 * count);
        for (moves, 0..) |*move, i| move.* = .{
            .actor = if (i < 2) first else second,
            .history = @fromBackingInt(@intCast(if (i < 2) i else i - 2)),
            .actions = 2,
        };
        self.nodes[0] = .success;
        self.nodes[1] = .failure;
        var k: usize = 0;
        for (0..4) |world| {
            if ((source.worlds >> @intCast(world)) & 1 == 0) continue;
            const a = world / 2;
            const b = world % 2;
            const parity: usize = (source.target >> @intCast(world)) & 1;
            const base = 2 + 3 * k;
            for (&self.branches[k], 0..) |*child, x| {
                const view = if (early) 2 * b + x else b;
                self.nodes[base + x] = .{ .choose = .{
                    .move = @fromBackingInt(@intCast(2 + view)),
                    .children = if (parity == x) &zero else &one,
                } };
                child.* = node(base + x);
            }
            self.nodes[base + 2] = .{ .choose = .{
                .move = @fromBackingInt(@intCast(a)),
                .children = &self.branches[k],
            } };
            self.worlds[k] = node(base + 2);
            k += 1;
        }
        self.nodes[n - 1] = .{ .all = self.worlds[0..k] };
        return .{ .moves = moves, .nodes = self.nodes[0..n] };
    }
};

fn traversal(game: s.Game) usize {
    return game.moves.len + game.nodes.len + 7 * game.nodes[game.nodes.len - 1].all.len;
}

pub fn compile(source: Round, limits: *Limits) !Result {
    var scratch: Scratch = undefined;
    const game = try scratch.lower(source, limits);
    const total = try game.domain();
    try limits.charge(total * traversal(game));
    const search = try game.enumerate(scratch.work(), &scratch.programs);
    if (search.status() != .exact) return error.Exhausted;
    var winners: u64 = 0;
    for (search.checked, 0..) |verdict, i| {
        if (verdict == .success) winners |= @as(u64, 1) << @intCast(i);
    }
    try limits.charge(0);
    return .{ .total = @intCast(total), .winners = winners };
}

pub fn project(source: Round, index: u8, limits: *Limits) !Pair {
    return (try programs(source, index, limits)).joint;
}

const Programs = struct {
    joint: Pair,
    recipient: d.context.LocalChoice,
};

pub fn programs(source: Round, index: u8, limits: *Limits) !Programs {
    var scratch: Scratch = undefined;
    const game = try scratch.lower(source, limits);
    try limits.charge(2 * traversal(game));
    if (try game.inspect(index, scratch.work()) != .success) return error.InvalidProgram;
    var pair = Pair{
        .a = .{ .disclosed = false },
        .b = .{ .disclosed = source.disclosure == .early },
    };
    var recipient = pair.b;
    for (game.nodes) |point| {
        if (point != .choose) continue;
        const i = @backingInt(point.choose.move);
        const binding = scratch.bindings[i];
        const move = game.moves[i];
        const view = @backingInt(move.history);
        const value: u1 = @intCast(binding.action);
        if (move.actor == second) recipient.actions[view] = value;
        if (!binding.reached) continue;
        const actor = if (move.actor == first) &pair.a else &pair.b;
        actor.actions[view] = value;
    }
    try limits.charge(0);
    return .{ .joint = pair, .recipient = recipient };
}
