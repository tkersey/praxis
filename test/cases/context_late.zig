const std = @import("std");
const p = @import("praxis");
const d = p.data;
const oracle = @import("oracle").late;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;

const prefixes = [_][]const u8{ "", "a", "aba", "ab", "abba", "abb" };
const terminal = prefixes.len;
const seal = 2;
const actions = 3;

fn redundant193() [actions * (terminal + 1)]d.Edge {
    var edges: [actions * (terminal + 1)]d.Edge = undefined;
    for (0..terminal) |i| {
        const state: u32 = @intCast(i);
        for (0..2) |letter| {
            const shift: u3 = @intCast(4 * letter + 2 * (state % 2));
            const digit = (@as(u8, 193) >> shift) & 3;
            const count: u32 = @min(2, state / 2 + digit / 2);
            edges[actions * i + letter] = .{ .output = 0, .target = count * 2 + digit % 2 };
        }
        edges[actions * i + seal] = .{ .output = if (state >= 4) 2 else 1, .target = terminal };
    }
    @memset(edges[actions * terminal ..], .{ .output = 3, .target = terminal });
    return edges;
}

fn requireSeparated(machine: d.Machine) !void {
    const count = machine.states.len;
    var apart: [terminal + 1][terminal + 1]bool = @splat(@splat(false));
    var changed = true;
    while (changed) {
        changed = false;
        for (0..count) |i| {
            for (0..i) |j| {
                if (apart[i][j] or machine.states[i].sort != machine.states[j].sort) continue;
                for (0..actions) |a| {
                    const left = try machine.transition(@intCast(i), @intCast(a));
                    const right = try machine.transition(@intCast(j), @intCast(a));
                    if (left.output != right.output or (a != seal and apart[left.target][right.target])) {
                        apart[i][j] = true;
                        apart[j][i] = true;
                        changed = true;
                        break;
                    }
                }
            }
        }
    }
    for (0..count) |i| {
        for (0..i) |j| if (machine.states[i].sort == machine.states[j].sort and !apart[i][j]) return error.Redundant;
    }
}

fn push(machine: d.Machine, initial: u32, word: []const u8) !u32 {
    var state = initial;
    for (word) |letter| {
        const edge = try machine.transition(state, letter - 'a');
        try equal(0, edge.output);
        state = edge.target;
    }
    return state;
}

fn checkWords(machine: d.Machine, classes: []const u32) !void {
    for (prefixes, 0..) |word, i| {
        const state = try push(machine, classes[0], word);
        try equal(classes[i], state);
        for ([_][]const u8{ "", "a", "b", "ab", "bb", "abb" }) |suffix| {
            const answer = try machine.transition(try push(machine, state, suffix), seal);
            try equal(classes[terminal], answer.target);
            try equal(@as(u32, if (oracle.table193(word, suffix)) 2 else 1), answer.output);
        }
    }
}

test "§13.2 table 193 identity simulates every reachable edge but retains redundant control" {
    var states: [terminal + 1]d.State = @splat(.{ .sort = 0, .view = 0 });
    states[terminal].sort = 1;
    const edges = redundant193();
    const raw: d.Machine = .{ .states = &states, .edges = &edges, .action_count = actions };
    const identity = [_]u32{ 0, 1, 2, 3, 4, 5, 6 };
    try checkWords(raw, &identity);
    try p.quotient.verify(raw, raw, &identity);
    try reject(error.Redundant, requireSeparated(raw));

    var result = try p.quotient.minimize(alloc, raw, .{});
    defer result.deinit();
    try p.quotient.verify(raw, result.machine, result.classes);
    try checkWords(result.machine, result.classes);
    try requireSeparated(result.machine);
    try equal(5, result.machine.states.len - 1);
    try equal(result.classes[4], result.classes[5]);

    var changed = edges;
    changed[actions * 5 + seal].output = 1;
    var altered = raw;
    altered.edges = &changed;
    try reject(error.InvalidCertificate, p.quotient.verify(raw, altered, &identity));
}
