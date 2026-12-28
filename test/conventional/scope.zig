const std = @import("std");
const Scoped = @import("root.zig").Scoped;
const histories = [_][]const u8{
    &.{},
    &.{0},
    &.{1},
    &.{ 0, 2 },
    &.{ 0, 3 },
    &.{ 1, 2 },
    &.{ 1, 3 },
};
const Table = [histories.len][4][3]u8; // prior sort, output, successor history

fn append(history: []const u8, action: usize) !u8 {
    for (histories, 0..) |candidate, i| {
        if (candidate.len != history.len + 1 or candidate[history.len] != action) continue;
        if (std.mem.startsWith(u8, candidate, history)) return @intCast(i);
    }
    return error.InvalidAcceptance;
}

fn dispatch(code: usize) !Table {
    var states: [histories.len]Scoped = undefined;
    for (histories, &states) |path, *state| {
        state.* = .{
            .handlers = .{ @truncate(code), @truncate(code >> 2), @truncate(code >> 4) },
            .outer = code & 64 != 0,
            .show_receiver = code & 128 != 0,
        };
        for (path) |action| if (state.step(action) == 0) return error.InvalidHistory;
    }
    var table: Table = undefined;
    for (&table, 0..) |*row, i| {
        for (row, 0..) |*edge, a| {
            var next = states[i];
            const output = next.step(@intCast(a));
            const target: u8 = if (output == 0) @intCast(i) else try append(histories[i], a);
            if (!std.meta.eql(next, states[target])) return error.InvalidSuccessor;
            edge.* = .{ @intCast(states[i].phase()), @intCast(output), target };
        }
    }
    return table;
}

fn mismatches(code: usize, table: Table) !usize {
    var wrong: usize = 0;
    for (table, 0..) |row, i| {
        const sort: u8 = if (i == 0) 3 else if (i <= 2) 4 else 5;
        for (row, 0..) |edge, a| {
            var target = i;
            var output: usize = 0;
            if (sort == 3 and a < 2) {
                target = 1 + a;
                output = 1;
            } else if (sort == 4 and a >= 2) {
                target = 3 + 2 * (i - 1) + (a - 2);
                const receiver = if (code % 128 >= 64) 2 else i - 1;
                const bit = (code >> @intCast(2 * receiver + (3 - a))) & 1;
                output = 2 + bit;
                if (code >= 128) output += 2 * receiver;
            }
            if (edge[0] != sort or edge[2] != target) return error.InvalidTransition;
            if (edge[1] != output) wrong += 1;
        }
    }
    return wrong;
}

pub fn main(init: std.process.Init) !void {
    var tables: [256]Table = undefined;
    var hidden_errors: usize = 0;
    for (&tables, 0..) |*table, code| {
        table.* = try dispatch(code);
        if (try mismatches(code, table.*) != 0) return error.InvalidReceipt;
        hidden_errors += try mismatches(code, tables[code & 127]);
    }
    if (hidden_errors != 384) return error.InsensitiveChecker;
    try std.Io.File.stdout().writeStreamingAll(init.io, std.mem.asBytes(&tables));
}
