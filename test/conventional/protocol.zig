const std = @import("std");
const History = @import("root.zig").History;
const Profile = enum(u16) { inspect = 0, activate = 10, remove = 14, amend = 18 };
const Edge = struct { output: u32, target: u32 };
const Row = struct { class: u32, sort: u16, view: u32, edges: []Edge };
const Table = struct { actions: u16, states: usize, entries: [64]u32, rows: []Row };

fn enumerate(alloc: std.mem.Allocator, profile: Profile) !Table {
    const count: usize = if (profile == .inspect) 64 else 256;
    var table = Table{
        .actions = @backingInt(profile),
        .states = count,
        .entries = undefined,
        .rows = try alloc.alloc(Row, count),
    };
    var histories: [256]History = undefined;
    for (&table.entries, 0..) |*entry, i| {
        entry.* = @intCast(i);
        histories[i] = .{ .x = @intCast(i / 16), .allowed = @intCast(i % 16) };
    }
    var seen: usize = table.entries.len;
    for (table.rows, 0..) |*row, i| {
        if (i == seen) return error.MissingHistory;
        const prior = histories[i];
        const edges = try alloc.alloc(Edge, table.actions);
        for (edges, 0..) |*edge, a| {
            var next = prior;
            const output = try next.dispatch(table.actions, @intCast(a));
            var target: usize = 0;
            while (target < seen and !std.meta.eql(histories[target], next)) target += 1;
            if (target == seen) {
                if (seen == count) return error.ExtraHistory;
                histories[seen] = next;
                seen += 1;
            }
            edge.* = .{ .output = output, .target = @intCast(target) };
        }
        row.* = .{
            .class = @intCast(i),
            .sort = switch (prior.accepted) {
                .open => 0,
                .armed => 1,
                .done => 2,
            },
            .view = prior.view(),
            .edges = edges,
        };
    }
    return table;
}

fn require(edge: Edge, output: u32, target: usize) !void {
    if (edge.output != output or edge.target != target) return error.InvalidEdge;
}

fn checkAccepted(rows: []const Row, armed: usize, y: usize, answers: usize) !void {
    for ([_]?usize{ null, 0, 1 }) |consumed| {
        const i = if (consumed) |r| 2 * armed + r else armed;
        const row = rows[i];
        if (row.view != (if (consumed == null) @as(u32, 16) else 17)) return error.InvalidView;
        for (row.edges, 0..) |edge, a| {
            if (a < 4) {
                try require(edge, if (a == y) 1 else 3, i);
            } else if (a < 6 and (consumed == null or consumed == a - 4)) {
                const r = a - 4;
                const answer = (answers >> @intCast(1 - r)) & 1;
                try require(edge, @intCast(6 + 3 * r + answer), 2 * armed + r);
            } else {
                try require(edge, if (a < 6) 3 else 4, i);
            }
        }
    }
}

fn check(table: Table, profile: Profile) !void {
    const count: usize = if (profile == .inspect) 64 else 256;
    if (table.actions != @backingInt(profile) or table.states != count or table.rows.len != count)
        return error.InvalidDomain;
    for (table.rows, 0..) |row, i| {
        const sort: u16 = if (i < 64) 0 else if (i < 128) 1 else 2;
        if (row.class != i or row.sort != sort or row.edges.len != table.actions)
            return error.InvalidDomain;
    }
    var armed: usize = 64;
    for (table.entries, 0..) |entry, i| {
        if (entry != i) return error.InvalidEntry;
        const row = table.rows[i];
        var menu: u32 = 0;
        for (0..4) |y| {
            const answers = (i / 16) ^ y;
            const demand = (@as(usize, 1) << @intCast(answers >> 1)) |
                (@as(usize, 4) << @intCast(answers & 1));
            const admitted = i & demand == demand;
            if (admitted) menu |= @as(u32, 1) << @intCast(y);
            if (profile == .inspect) continue;
            if (admitted) {
                if (armed >= 128) return error.ExtraHistory;
                try require(row.edges[y], 1, armed);
                try checkAccepted(table.rows, armed, y, answers);
                armed += 1;
            } else try require(row.edges[y], 2, i);
        }
        if (row.view != menu) return error.InvalidView;
        if (profile == .inspect) continue;
        for (row.edges[4..10]) |edge| try require(edge, 4, i);
        for (row.edges[10..], 0..) |edge, edit| {
            const atom = @as(usize, 1) << @intCast(edit % 4);
            try require(edge, 5, if (edit < 4) i & ~atom else i | atom);
        }
    }
    if (profile != .inspect and armed != 128) return error.MissingHistory;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.InvalidArguments;
    const profile = std.meta.stringToEnum(Profile, args[1]) orelse return error.InvalidArguments;
    const table = try enumerate(arena, profile);
    try check(table, profile);
    const json = try std.json.Stringify.valueAlloc(arena, table, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
}

test "receipt replay cannot reopen a consumed reply or change the original answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const table = try enumerate(arena.allocator(), .amend);
    try check(table, .amend);
    const replay = &table.rows[128].edges[4];
    replay.target = 64;
    try std.testing.expectError(error.InvalidEdge, check(table, .amend));
    replay.target = 128;
    replay.output += 1;
    try std.testing.expectError(error.InvalidEdge, check(table, .amend));
}
