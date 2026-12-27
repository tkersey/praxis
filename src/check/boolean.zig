pub const context = @import("context_proof.zig");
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

pub fn verify(
    term: law.Term,
    promise: law.Promise,
    binding: [32]u8,
    m: d.Machine,
    map: []const u32,
    budget: *d.DerivationLimits,
) !void {
    try budget.charge(1 + 2 * @as(u64, term.len));
    if (!std.mem.eql(u8, &binding, &try term.binding(promise))) return invalid;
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
    var truth: [4][4][2]u1 = undefined;
    for (&truth, 0..) |*row, x| {
        for (row, 0..) |*pair, y| {
            for (pair, 0..) |*bit, r| {
                try budget.charge(2 * @as(u64, term.len));
                bit.* = try term.evaluate(@intCast(x), @intCast(y), @intCast(r));
            }
        }
    }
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
