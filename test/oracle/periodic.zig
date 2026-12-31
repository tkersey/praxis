const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Action = enum { stay, inc, dec, clear };
pub const Program = struct {
    blocks: []const u8,
    initial: u8,
    grants: [6]?u8 = @splat(null),
    allowed: u8,
    actions: [2]Action,
    word: []const u8,
};

pub const Clients = struct {
    down: u3 = 0b111,
    actions: [2]Action = .{ .stay, .inc },
    modulus: u8 = 2,

    pub const Answers = [13][4]u8;

    pub fn observe(self: Clients, flags: u12) Answers {
        std.debug.assert(self.modulus == 2 or self.modulus == 3);
        var answers: Answers = undefined;
        for (&answers, 0..) |*scripts, increments| {
            for (scripts, 0..) |*answer, probe| {
                var pending = flags;
                var value: u8 = @intCast(increments);
                answer.* = 0;
                for (0..3) |block| {
                    for (0..4) |_| {
                        value = apply(self.actions[pending & 1], value);
                        pending >>= 1;
                    }
                    answer.* = (answer.* << 2) | (value % self.modulus);
                    if (probe != block + 1) continue;
                    const allowed = self.down & (@as(u3, 1) << @intCast(block)) != 0;
                    const owed = allowed and value == 0;
                    value = if (allowed) value -| 1 else value + 1;
                    answer.* = (answer.* << 2) | (value % self.modulus);
                    value += @intFromBool(owed);
                }
            }
        }
        return answers;
    }
};

fn apply(action: Action, value: u8) u8 {
    return switch (action) {
        .stay => value,
        .inc => value + 1,
        .dec => value -| 1,
        .clear => 0,
    };
}

const State = struct {
    flags: u8,
    budget: u8,
    site: u8 = 0,
    depth: u8 = 0,
    saved: u8 = 0,
    counter: u8 = 0,
};

pub const absent = std.math.maxInt(u16);
const Row = struct {
    site: u8,
    budget: u8,
    depth: u8,
    read: u8,
    edges: [3]u16 = @splat(absent),
};

pub const Kernel = struct { entries: []const u16, rows: []const Row };

const states_max = 63 * 11 * 21;
const Graph = struct {
    arena: Allocator,
    program: Program,
    nodes: std.array_hash_map.Auto(State, Row) = .empty,

    fn intern(g: *Graph, state: State) !u16 {
        var bound = state.budget;
        for (g.program.blocks[state.site..], state.site + 1..) |width, next| {
            bound += width + (g.program.grants[next] orelse 0);
        }
        var key = state;
        const period: u8 = @intCast(g.program.word.len);
        if (key.counter >= bound) key.counter = bound + (key.counter - bound) % period;
        const index = (try g.nodes.getOrPut(g.arena, key)).index;
        if (index >= states_max) return error.OracleBoundExceeded;
        return @intCast(index);
    }

    fn step(g: *Graph, state: State) !Row {
        const p = g.program;
        var row: Row = .{
            .site = state.site,
            .depth = state.depth,
            .budget = state.budget,
            .read = p.word[state.counter % p.word.len],
        };
        var up = state;
        up.counter += 1;
        row.edges[0] = try g.intern(up);
        if (state.budget > 0 and p.allowed & (@as(u8, 1) << @intCast(state.site)) != 0) {
            var nested = state;
            nested.saved = (state.saved << 1) | @as(u8, @intFromBool(state.counter == 0));
            nested.depth += 1;
            nested.budget -= 1;
            nested.counter -|= 1;
            row.edges[1] = try g.intern(nested);
        }

        var ret = state;
        if (ret.depth > 0) {
            ret.counter += ret.saved & 1;
            ret.saved >>= 1;
            ret.depth -= 1;
        } else if (ret.site < p.blocks.len) {
            for (0..p.blocks[ret.site]) |_| {
                ret.counter = apply(p.actions[ret.flags & 1], ret.counter);
                ret.flags >>= 1;
            }
            ret.site += 1;
            ret.budget = p.grants[ret.site] orelse ret.budget;
        } else return row;
        row.edges[2] = try g.intern(ret);
        return row;
    }

    fn refine(g: *Graph, entries: usize) !Kernel {
        const rows = g.nodes.values();
        const labels = try g.arena.alloc(u16, rows.len);
        const next = try g.arena.alloc(u16, rows.len);
        @memset(labels, 0);
        var partition: std.array_hash_map.Auto(Row, void) = .empty;
        for (0..rows.len) |_| {
            partition.clearRetainingCapacity();
            for (rows, next) |row, *label| {
                var key = row;
                for (&key.edges) |*edge| {
                    if (edge.* != absent) edge.* = labels[edge.*];
                }
                label.* = @intCast((try partition.getOrPut(g.arena, key)).index);
            }
            if (std.mem.eql(u16, labels, next)) {
                return .{ .entries = labels[0..entries], .rows = partition.keys() };
            }
            @memcpy(labels, next);
        }
        return error.RefinementDidNotConverge;
    }
};

pub fn interpret(arena: Allocator, program: Program) !Kernel {
    if (program.initial > 2 or program.grants[0] != null or
        program.word.len == 0 or program.word.len > 4) return error.InvalidFixture;
    var flags: usize = 0;
    for (program.blocks, 1..) |width, site| {
        flags += width;
        if (width == 0 or flags > 5 or (program.grants[site] orelse 0) > 2) {
            return error.InvalidFixture;
        }
    }
    var g: Graph = .{ .arena = arena, .program = program };
    const entries = @as(usize, 1) << @intCast(flags);
    for (0..entries) |raw| {
        _ = try g.intern(.{ .flags = @intCast(raw), .budget = program.initial });
    }
    for (0..states_max) |i| {
        if (i == g.nodes.count()) break;
        const row = try g.step(g.nodes.keys()[i]);
        g.nodes.values()[i] = row;
    }
    return g.refine(entries);
}

test "an increment before return distinguishes reset from keeping the initial zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const k = try interpret(arena.allocator(), .{
        .blocks = &.{2},
        .initial = 0,
        .allowed = 0,
        .actions = .{ .stay, .clear },
        .word = &.{ 0, 1 },
    });
    try std.testing.expect(k.entries[0] != k.entries[3]);
    for (k.entries, [_]u8{ 1, 0, 0, 0 }) |entry, expected| {
        const up = k.rows[entry].edges[0];
        const ret = k.rows[up].edges[2];
        try std.testing.expectEqual(expected, k.rows[ret].read);
    }
}
