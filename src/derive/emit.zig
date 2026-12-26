const std = @import("std");
const law = @import("law");
const d = @import("praxis_data");
const q = @import("quotient.zig");
const factor = @import("factor.zig");

const History = struct {
    x: u2,
    allowed: u4,
    y: ?u2 = null,
    r: ?u1 = null,
    fn index(self: History) usize {
        const open = @as(usize, self.x) * 16 + self.allowed;
        const assigned = open * 4 + (self.y orelse return open);
        return 64 + if (self.r) |r| 256 + 2 * assigned + r else assigned;
    }
};
const Rows = struct {
    menus: [64]u8,
    outputs: [4][4][2]u1,
    fn lower(term: law.Term) !Rows {
        const port = try law.derive(term);
        var rows: Rows = undefined;
        for (port.demands, 0..) |demands, x| {
            var target: [4]u64 = undefined;
            for (demands, 0..) |demand, y| target[y] = demand;
            const cover = (try factor.lift(&.{ 1, 2, 4, 8 }, &target)).exact;
            for (0..16) |s| rows.menus[x * 16 + s] = @intCast(try cover.decode(s, 15));
            for (cover.groups(), 0..) |group, y| {
                rows.outputs[x][y] = .{ @truncate(group >> 1), @truncate(group >> 3) };
            }
        }
        return rows;
    }
};

const Worklist = struct {
    queue: [64 + 256 + 512]History = undefined,
    positions: [64 + 256 + 512]?u32 = @splat(null),
    len: u32 = 0,

    fn intern(self: *Worklist, h: History) u32 {
        const pos = &self.positions[h.index()];
        if (pos.*) |i| return i;
        pos.* = self.len;
        self.queue[self.len] = h;
        self.len += 1;
        return pos.*.?;
    }

    fn advance(self: *Worklist, rows: *const Rows, promise: law.Promise, i: u32, a: u16) d.Edge {
        var h = self.queue[i];
        const refused = d.Edge{ .target = i, .output = 4 };
        if (a < 4) {
            if (h.y) |y| return .{ .target = i, .output = if (y == a) 1 else 3 };
            if (rows.menus[h.index()] & (@as(u8, 1) << @intCast(a)) == 0) return .{ .target = i, .output = 2 };
            h.y = @intCast(a);
            return .{ .target = self.intern(h), .output = 1 };
        }
        if (a < 6) {
            const y = h.y orelse return refused;
            const r: u1 = @intCast(a - 4);
            if (h.r) |prior| if (prior != r) return .{ .target = i, .output = 3 };
            h.r = r;
            return .{ .target = self.intern(h), .output = promise.receipt(r, rows.outputs[h.x][y][r]) };
        }
        if (a < 10 or h.y != null) return refused;
        const atom = @as(u4, 1) << @truncate(a - 10);
        if (a < 14) h.allowed &= ~atom else h.allowed |= atom;
        return .{ .target = self.intern(h), .output = 5 };
    }
};

pub fn lower(alloc: std.mem.Allocator, term: law.Term, promise: law.Promise, limits: q.Limits) !q.Result {
    var budget = limits;
    try budget.charge(term.len + 1);
    const rows = try Rows.lower(term);
    const actions = promise.profile.actionCount();
    var count: usize = 64;
    if (actions > 0) for (rows.menus) |menu| {
        count += @as(usize, @popCount(menu)) * 3;
    };
    const num_edges = count * actions;
    if (count > limits.max_states or num_edges > limits.max_edges) return error.Exhausted;
    try budget.charge(count + num_edges);
    const states = try alloc.alloc(d.State, count);
    defer alloc.free(states);
    const edges = try alloc.alloc(d.Edge, num_edges);
    defer alloc.free(edges);
    var work = Worklist{};
    for (0..64) |i| _ = work.intern(.{ .x = @intCast(i / 16), .allowed = @truncate(i) });
    for (states, 0..) |*s, i| {
        if (i >= work.len) return error.InvalidMachine;
        const h = work.queue[i];
        s.* = if (h.r != null) .{ .sort = 2, .view = 17 } else if (h.y != null) .{ .sort = 1, .view = 16 } else .{ .sort = 0, .view = rows.menus[i] };
        for (0..actions) |a| edges[i * actions + a] = work.advance(&rows, promise, @intCast(i), @intCast(a));
    }
    if (work.len != count) return error.InvalidMachine;
    return q.minimize(alloc, .{ .states = states, .edges = edges, .action_count = actions }, budget);
}
