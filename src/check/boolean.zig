const std = @import("std");
const d = @import("praxis_data");
const law = @import("law");
const invalid = error.InvalidCertificate;

const Simulation = struct {
    m: d.Machine,
    map: []const u32,
    fn view(self: Simulation, i: usize, phase: u16, observed: u32) !void {
        const actual = self.m.states[self.map[i]];
        if (actual.sort != phase or actual.view != observed) return invalid;
    }
    fn edge(self: Simulation, i: usize, a: u16, output: u32, next: usize) !void {
        const observed = try self.m.transition(self.map[i], a);
        if (observed.output != output or observed.target != self.map[next]) return invalid;
    }
};

pub fn verify(term: law.Term, promise: law.Promise, binding: [32]u8, m: d.Machine, map: []const u32) !void {
    if (!std.mem.eql(u8, &binding, &try term.binding(promise))) return invalid;
    if (m.action_count != promise.profile.actionCount() or map.len < 64 or map.len > 832 or m.states.len > map.len or m.edges.len != m.states.len * m.action_count) return invalid;
    var seen: usize = 0;
    for (map) |class| {
        if (class > seen or class >= m.states.len) return invalid;
        if (class == seen) seen += 1;
    }
    if (seen != m.states.len) return invalid;

    const sim = Simulation{ .m = m, .map = map };
    var admitted: usize = 0;
    var menus: [64]u8 = @splat(0);
    for (&menus, 0..) |*mask, i| {
        for (0..4) |y| {
            for (0..2) |r| {
                const z = try term.evaluate(@intCast(i / 16), @intCast(y), @intCast(r));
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
        return;
    }
    if (map.len != 64 + 3 * admitted) return invalid;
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
            for (0..2) |r| {
                const terminal = 64 + admitted + 2 * j + r;
                const z = try term.evaluate(@intCast(i / 16), @intCast(y), @intCast(r));
                const output: u32 = @intCast(6 + 3 * r + if ((promise.visible >> @intCast(r)) & 1 == 1) @as(usize, z) else 2);
                try sim.edge(armed, @intCast(4 + r), output, terminal);
                try sim.view(terminal, 2, 17);
                try sim.edge(terminal, @intCast(4 + r), output, terminal);
                try sim.edge(terminal, @intCast(5 - r), 3, terminal);
                for ([_]usize{ armed, terminal }) |k| {
                    for (0..4) |a| try sim.edge(k, @intCast(a), if (a == y) 1 else 3, k);
                    for (6..m.action_count) |a| try sim.edge(k, @intCast(a), 4, k);
                }
            }
            j += 1;
        }
        for (4..10) |a| try sim.edge(i, @intCast(a), 4, i);
        for (10..m.action_count) |a| {
            const atom = @as(usize, 1) << @intCast((a - 10) % 4);
            try sim.edge(i, @intCast(a), 5, if (a < 14) i & ~atom else i | atom);
        }
    }
}
