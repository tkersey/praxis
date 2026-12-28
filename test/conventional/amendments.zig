const std = @import("std");

const Mode = enum { inspect, remove, edit };
const Edge = struct { output: u8, target: usize };
const Row = struct { class: usize, view: usize, edges: []Edge };

fn bit(index: usize) usize {
    return @as(usize, 1) << @intCast(index);
}

const Program = struct {
    replies: usize,
    mode: Mode,

    fn actions(self: Program) usize {
        return switch (self.mode) {
            .inspect => 0,
            .remove => 2 * self.replies,
            .edit => 4 * self.replies,
        };
    }

    fn dispatch(self: Program, initial: usize, history: []const usize) !Edge {
        const width = 2 * self.replies;
        if (initial >= bit(width)) return error.InvalidMask;
        var mask = initial;
        for (history) |action| {
            if (action >= self.actions()) return error.InvalidAction;
            if (action < width) mask &= ~bit(action) else mask |= bit(action - width);
        }
        return .{ .output = 0, .target = mask };
    }

    fn view(self: Program, mask: usize) usize {
        var prefixes: usize = 1;
        for (0..self.replies) |r| {
            const choices = (mask >> @intCast(2 * r)) & 3;
            var next: usize = 0;
            for (0..bit(r)) |prefix| {
                if (prefixes & bit(prefix) != 0) next |= choices << @intCast(2 * prefix);
            }
            prefixes = next;
        }
        return prefixes;
    }

    fn enumerate(self: Program, arena: std.mem.Allocator) ![]Row {
        const rows = try arena.alloc(Row, bit(2 * self.replies));
        for (rows, 0..) |*row, mask| {
            const edges = try arena.alloc(Edge, self.actions());
            for (edges, 0..) |*edge, a| edge.* = try self.dispatch(mask, &.{a});
            row.* = .{ .class = mask, .view = self.view(mask), .edges = edges };
        }
        return rows;
    }

    fn check(self: Program, rows: []const Row) !void {
        const width = 2 * self.replies;
        const count = bit(width);
        if (rows.len != count) return error.InvalidDomain;
        const arity: usize = switch (self.mode) {
            .inspect => 0,
            .remove => width,
            .edit => width * 2,
        };
        const policies = bit(self.replies);
        for (rows, 0..) |row, mask| {
            if (row.class != mask or row.edges.len != arity) return error.InvalidDomain;
            if (row.view >= bit(policies)) return error.InvalidMenu;
            for (0..policies) |policy| {
                var demand: usize = 0;
                for (0..self.replies) |r| {
                    const answer = @intFromBool(policy & bit(self.replies - r - 1) != 0);
                    demand |= bit(2 * r + answer);
                }
                const permitted = demand & mask == demand;
                if ((row.view & bit(policy) != 0) != permitted) return error.InvalidMenu;
            }
            for (row.edges, 0..) |edge, action| {
                if (edge.output != 0 or edge.target >= count) return error.InvalidEdge;
                for (0..width) |i| {
                    const present = if (action % width == i)
                        action >= width
                    else
                        mask & bit(i) != 0;
                    if ((edge.target & bit(i) != 0) != present) return error.InvalidEdge;
                }
            }
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 or args[1].len != 1 or args[1][0] < '1' or args[1][0] > '4')
        return error.InvalidArguments;
    const program = Program{
        .replies = args[1][0] - '0',
        .mode = std.meta.stringToEnum(Mode, args[2]) orelse return error.InvalidArguments,
    };
    const rows = try program.enumerate(arena);
    try program.check(rows);
    const json = try std.json.Stringify.valueAlloc(arena, .{
        .actions = program.actions(),
        .states = rows.len,
        .rows = rows,
    }, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
}

test "preserve ordered edits, reject a missing addition even when both current menus are empty" {
    const program = Program{ .replies = 3, .mode = .edit };
    try std.testing.expectEqual(16, (try program.dispatch(0, &.{ 10, 4, 10 })).target);
    try std.testing.expectEqual(0, (try program.dispatch(0, &.{ 10, 10, 4 })).target);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try program.enumerate(arena.allocator());
    try program.check(rows);
    try std.testing.expectEqual(rows[0].view, rows[16].view);
    rows[0].edges[10].target = 0;
    try std.testing.expectError(error.InvalidEdge, program.check(rows));
}
