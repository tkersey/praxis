pub const context = @import("context_proof.zig");
pub const periodic = @import("periodic.zig");
const std = @import("std");
const d = @import("praxis_data");
const law = @import("law");
const invalid = error.InvalidCertificate;

const Simulation = struct {
    budget: *d.DerivationLimits,
    m: d.Machine,
    map: []const u32,
    fn view(self: Simulation, i: usize, phase: u16, observed: u32) !void {
        try self.budget.charge(1);
        const actual = self.m.states[self.map[i]];
        if (actual.sort != phase or actual.view != observed) return invalid;
    }
    fn replay(self: Simulation, i: usize, y: usize) !void {
        for (0..4) |a| try self.edge(i, @intCast(a), if (a == y) 1 else 3, i);
        for (6..self.m.action_count) |a| try self.edge(i, @intCast(a), 4, i);
    }
    fn edge(self: Simulation, i: usize, a: u16, output: u32, next: usize) !void {
        try self.budget.charge(1);
        const observed = try self.m.transition(self.map[i], a);
        if (observed.output != output or observed.target != self.map[next]) return invalid;
    }
};

fn verifyTransitions(
    sim: Simulation,
    promise: law.Promise,
    truth: *const [4][4][2]u1,
    menus: *const [64]u8,
    admitted: usize,
) !void {
    var j: usize = 0;
    for (menus, 0..) |menu, i| {
        for (0..4) |y| {
            if (menu & (@as(u8, 1) << @intCast(y)) == 0) {
                try sim.edge(i, @intCast(y), 2, i);
                continue;
            }
            const armed = 64 + j;
            try sim.edge(i, @intCast(y), 1, armed);
            try sim.view(armed, 1, 16);
            try sim.replay(armed, y);
            for (0..2) |r| {
                const terminal = 64 + admitted + 2 * j + r;
                const z = truth[i / 16][y][r];
                const bit: usize = if ((promise.visible >> @intCast(r)) & 1 == 1) z else 2;
                const output: u32 = @intCast(6 + 3 * r + bit);
                try sim.edge(armed, @intCast(4 + r), output, terminal);
                try sim.view(terminal, 2, 17);
                try sim.edge(terminal, @intCast(4 + r), output, terminal);
                try sim.edge(terminal, @intCast(5 - r), 3, terminal);
                try sim.replay(terminal, y);
            }
            j += 1;
        }
        for (4..10) |a| try sim.edge(i, @intCast(a), 4, i);
        for (10..sim.m.action_count) |a| {
            const atom = @as(usize, 1) << @intCast((a - 10) % 4);
            try sim.edge(i, @intCast(a), 5, if (a < 14) i & ~atom else i | atom);
        }
    }
}

const Truth = [4][4][2]u1;

pub fn evaluate(
    term: law.Term,
    promise: law.Promise,
    binding: [32]u8,
    port: law.Port,
    budget: *d.DerivationLimits,
) !Truth {
    try budget.charge(1 + 2 * @as(u64, term.len));
    if (!std.mem.eql(u8, &binding, &try term.binding(promise))) return invalid;
    var truth: Truth = undefined;
    for (&truth, 0..) |*row, x| {
        for (row, 0..) |*pair, y| {
            for (pair, 0..) |*bit, r| {
                try budget.charge(2 * @as(u64, term.len));
                bit.* = try term.evaluate(@intCast(x), @intCast(y), @intCast(r));
            }
            try budget.charge(1);
            const demand = (@as(u8, 1) << pair[0]) | (@as(u8, 4) << pair[1]);
            if (port.demands[x][y] != demand) return invalid;
        }
    }
    return truth;
}

pub fn verify(
    truth: Truth,
    promise: law.Promise,
    m: d.Machine,
    map: []const u32,
    budget: *d.DerivationLimits,
) !void {
    if (m.action_count != promise.profile.actionCount() or map.len < 64 or map.len > 832 or
        m.states.len > map.len or m.edges.len != m.states.len * m.action_count) return invalid;
    try budget.charge(map.len);
    var seen: usize = 0;
    for (map) |class| {
        if (class > seen or class >= m.states.len) return invalid;
        if (class == seen) seen += 1;
    }
    if (seen != m.states.len) return invalid;

    const sim = Simulation{ .m = m, .map = map, .budget = budget };
    var admitted: usize = 0;
    var menus: [64]u8 = @splat(0);
    for (&menus, 0..) |*mask, i| {
        try budget.charge(4 * 2);
        for (0..4) |y| {
            for (0..2) |r| {
                const z = truth[i / 16][y][r];
                if (i & (@as(usize, 1) << @intCast(2 * r + z)) == 0) break;
            } else {
                mask.* |= @as(u8, 1) << @intCast(y);
                admitted += 1;
            }
        }
        try sim.view(i, 0, mask.*);
    }
    if (m.action_count == 0) {
        if (map.len != 64) return invalid;
        return budget.charge(0);
    }
    if (map.len != 64 + 3 * admitted) return invalid;
    try verifyTransitions(sim, promise, &truth, &menus, admitted);
    try budget.charge(0);
}
pub const action = @import("action_proof.zig");
pub const support = @import("support.zig");
pub const refinement = @import("refinement.zig");

pub fn verifyScope(
    source: law.Scope,
    m: d.Machine,
    map: []const u32,
    budget: *d.DerivationLimits,
) !void {
    try budget.charge(4);
    if (map.len != 4 or m.action_count != 4 or m.states.len > 4 or
        m.edges.len != 4 * m.states.len) return invalid;
    if (m.states.len > budget.max_states or m.edges.len > budget.max_edges) return error.Exhausted;
    const choices = if (source.target == .outer) [2]u2{ 2, 2 } else [2]u2{ 0, 1 };
    var answers: [2][2]u32 = undefined;
    for (choices, &answers) |receiver, *pair| {
        try budget.charge(2);
        const bits = source.handlers[receiver];
        const base: u32 = if (source.show_receiver) 2 + 2 * @as(u32, receiver) else 2;
        pair.* = .{ base + (bits >> 1), base + (bits & 1) };
    }
    const split = !std.meta.eql(answers[0], answers[1]);
    const terminal: u32 = if (split) 3 else 2;
    if (m.states.len != terminal + 1) return invalid;
    if (!std.mem.eql(u32, map, &.{ 0, 1, terminal - 1, terminal })) return invalid;
    const sim = Simulation{ .m = m, .map = map, .budget = budget };
    try sim.view(0, 3, 0);
    try sim.view(3, 5, 0);
    for (0..4) |a| {
        const code: u16 = @intCast(a);
        try sim.edge(0, code, @intFromBool(a < 2), if (a < 2) a + 1 else 0);
        try sim.edge(3, code, 0, 3);
    }
    for (answers, 1..) |pair, i| {
        try sim.view(i, 4, 0);
        try sim.edge(i, 0, 0, i);
        try sim.edge(i, 1, 0, i);
        try sim.edge(i, 2, pair[0], 3);
        try sim.edge(i, 3, pair[1], 3);
    }
    try budget.charge(0);
}
