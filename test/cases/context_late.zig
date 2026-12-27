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
    const apart = try alloc.alloc(bool, count * count);
    defer alloc.free(apart);
    @memset(apart, false);
    var changed = true;
    while (changed) {
        changed = false;
        for (0..count) |i| {
            for (0..i) |j| {
                if (apart[i * count + j] or machine.states[i].sort != machine.states[j].sort) {
                    continue;
                }
                for (0..machine.action_count) |a| {
                    const left = try machine.transition(@intCast(i), @intCast(a));
                    const right = try machine.transition(@intCast(j), @intCast(a));
                    if (left.output != right.output or
                        (a < seal and apart[left.target * count + right.target]))
                    {
                        apart[i * count + j] = true;
                        apart[j * count + i] = true;
                        changed = true;
                        break;
                    }
                }
            }
        }
    }
    for (0..count) |i| {
        for (0..i) |j| {
            if (machine.states[i].sort == machine.states[j].sort and !apart[i * count + j]) {
                return error.Redundant;
            }
        }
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

fn binaryWord(code: usize, buffer: *[8]u8) []const u8 {
    var bits = code;
    var at = buffer.len;
    while (bits > 1) : (bits >>= 1) {
        at -= 1;
        buffer[at] = "ab"[bits & 1];
    }
    return buffer[at..];
}

const Late = p.run.context.Late;

fn checkTerminalRefusals(
    plan: *const p.run.context.LatePlan,
    machine: d.Machine,
    expected_open: usize,
) !void {
    var finished = Late.initial(plan);
    _ = try finished.finish(0);
    var end: [p.run.cut_size]u8 = undefined;
    var restored = try Late.restore(plan, try finished.freeze(&end));
    try equal(d.State{ .sort = 1, .view = 0 }, machine.states[expected_open]);
    for (0..machine.action_count) |action| {
        const edge = try machine.transition(@intCast(expected_open), @intCast(action));
        try equal(3, edge.output);
        try equal(expected_open, edge.target);
        if (action < seal) {
            try reject(error.Finished, restored.push(if (action == 0) .a else .b));
        } else {
            try reject(error.Finished, restored.finish(@intCast(action - seal)));
        }
    }
    var after: [p.run.cut_size]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &end, try restored.freeze(&after));
}

fn checkFamily(source: p.law.context.Late, expected_open: usize) !void {
    var budget: d.DerivationLimits = .{};
    var image = try p.compiler.context.compileLate(alloc, source, &budget);
    defer image.deinit();
    const raw = try p.check.admit(alloc, image.bytes, image.expected, .{});
    defer raw.deinit();
    const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    const machine = raw.machine();
    try equal(expected_open + 1, machine.states.len);
    try equal(source.tables.len + 2, machine.action_count);
    try requireSeparated(machine);

    var classes: [512]u32 = undefined;
    var represented: [6 * 6 * 6 * 6]?u32 = @splat(null);
    var visits: [512]usize = @splat(0);
    for (1..classes.len) |code| {
        var buffer: [8]u8 = undefined;
        const word = binaryWord(code, &buffer);
        errdefer std.debug.print(
            "controls {d}, tables {any}, prefix '{s}'\n",
            .{ source.controls, source.tables, word },
        );
        var live = Late.initial(plan);
        for (word) |letter| try live.push(if (letter == 'a') .a else .b);
        try reject(error.InvalidSelector, live.finish(@intCast(source.tables.len)));
        var storage: [p.run.cut_size]u8 = undefined;
        const saved = try live.freeze(&storage);
        const state = try p.run.restore(raw, saved);
        const id = state.class;
        try equal(d.State{ .sort = 0, .view = 0 }, try p.run.view(raw, state));
        if (code == 1) {
            try equal(0, id);
        } else {
            const edge = try machine.transition(classes[code / 2], @intCast(code & 1));
            try equal(0, edge.output);
            try equal(id, edge.target);
        }
        classes[code] = id;
        visits[id] += 1;
        var key: usize = 0;
        for (source.tables, 0..) |table, ordinal| {
            const sample = oracle.scan(source.controls, table, word);
            const capped: usize = @min(sample.matches, 2);
            key = key * 6 + 2 * capped + sample.control;
            const answer = sample.matches >= 2;
            if (table == 193) try equal(oracle.table193(word, ""), answer);
            var resumed = try Late.restore(plan, saved);
            try equal(answer, try resumed.finish(@intCast(ordinal)));
            const edge = try machine.transition(id, @intCast(seal + ordinal));
            try equal(if (answer) @as(u32, 2) else 1, edge.output);
            try equal(expected_open, edge.target);
            var ended: [p.run.cut_size]u8 = undefined;
            const end_cut = try p.run.restore(raw, try resumed.freeze(&ended));
            try equal(edge.target, end_cut.class);
        }
        if (word.len < buffer.len and represented[key] == null) represented[key] = id;
        try equal(id, represented[key] orelse return error.MissingShortRepresentative);
    }
    var merged: usize = 0;
    for (visits[0..expected_open]) |count| {
        try std.testing.expect(count > 0);
        merged += count * (count - 1) / 2;
    }
    if (source.controls == 1 and std.mem.eql(u8, source.tables, &.{ 0, 1, 2, 3 })) {
        try equal(91624, merged);
    }
    try checkTerminalRefusals(plan, machine, expected_open);
}

// Every prefix through length eight covers all reachable rows, seals and terminal refusals.
test "§§7.1–2, 13.2, 13.4 prefixes up to 8 cover reachable rows, seals and terminal refusals" {
    try checkFamily(.{ .tables = &.{193} }, 5);
    try checkFamily(.{ .tables = &.{59} }, 4);
    try checkFamily(.{ .tables = &.{ 193, 59 } }, 10);
    try checkFamily(.{ .tables = &.{ 59, 193 } }, 10);
    try checkFamily(.{ .tables = &.{ 193, 59, 193 } }, 10);
    try checkFamily(.{ .tables = &.{ 1, 112, 184, 208 } }, 12);
    try checkFamily(.{ .controls = 1, .tables = &.{ 0, 1 } }, 3);
    try checkFamily(.{ .controls = 1, .tables = &.{ 0, 1, 2, 3 } }, 9);
}

test "§7.2 table 9 distinguishes empty and a only after at least three more letters" {
    inline for (.{ "", "a", "b", "aa", "ab", "ba", "bb" }) |suffix| {
        try equal(false, oracle.scan(2, 9, suffix).matches >= 2);
        try equal(false, oracle.scan(2, 9, "a" ++ suffix).matches >= 2);
    }
    try equal(1, oracle.scan(2, 9, "aaa").matches);
    try equal(2, oracle.scan(2, 9, "aaaa").matches);
    try checkFamily(.{ .tables = &.{9} }, 5);
}
