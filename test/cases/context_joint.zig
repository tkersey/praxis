const std = @import("std");
const joint = @import("oracle").joint;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

fn compareHistories(comptime width: usize, h: u8) !usize {
    const blocks = joint.returns / width;
    const Block = @Int(.unsigned, width);
    const Answers = [blocks + 1]u16;
    const State = [blocks + 1]u8;
    var classes: std.AutoHashMapUnmanaged(Answers, State) = .empty;
    defer classes.deinit(alloc);
    var states: std.AutoHashMapUnmanaged(State, void) = .empty;
    defer states.deinit(alloc);
    var totals: std.AutoHashMapUnmanaged([blocks]u8, void) = .empty;
    defer totals.deinit(alloc);

    for (0..4096) |raw| {
        const flags: u12 = @intCast(raw);
        const key = joint.observe(width, flags, h);
        var sums: [blocks]u8 = undefined;
        for (&sums, 0..) |*sum, i| {
            const block: Block = @truncate(flags >> @intCast(i * width));
            sum.* = @popCount(block);
        }
        try totals.put(alloc, sums, {});
        const state = joint.vector(0, sums, h);
        const entry = try classes.getOrPut(alloc, key);
        if (!entry.found_existing) entry.value_ptr.* = state;
        try equal(state, entry.value_ptr.*);
        try states.put(alloc, state, {});
    }
    try equal(comptime std.math.pow(usize, width + 1, blocks), totals.count());
    try equal(joint.count(width, h), classes.count());
    try equal(states.count(), classes.count());
    return classes.count();
}

test "§13.3 return probes and projected prefixes induce the same partition" {
    const expected = [_]usize{ 8, 15, 26, 42, 57, 75, 92, 106, 115, 121, 124, 125, 125 };
    for (expected, 0..) |four, i| {
        const h: u8 = @intCast(i);
        try equal(@min(13, i + 2), try compareHistories(12, h));
        try equal(four, try compareHistories(4, h));
        try equal(4096, try compareHistories(1, h));
    }
}

fn update(n: u8, sums: anytype, h: u8) !void {
    const state = joint.vector(n, sums, h);
    var next = state;
    for (&next) |*x| x.* = joint.project(x.* + 1, h);
    try equal(joint.vector(n + 1, sums, h), next);
    if (sums.len != 0) {
        try equal(joint.vector(n + sums[0], sums[1..].*, h), state[1..].*);
    }
    if (h == 0) return;

    const zero = state[0] == 0;
    for (&next, state) |*x, v| x.* = joint.project(v - @intFromBool(!zero), h - 1);
    try equal(joint.vector(n -| 1, sums, h - 1), next);
    if (zero) {
        for (&next) |*x| x.* = joint.project(x.* + 1, h - 1);
        try equal(joint.vector(1, sums, h - 1), next);
    }
}

test "§13.3 projection commutes with increments, block completion and open decrements" {
    var cases: usize = 0;
    inline for (0..5) |len| {
        for (0..std.math.pow(usize, 4, len)) |raw| {
            var sums: [len]u8 = undefined;
            for (&sums, 0..) |*sum, i| sum.* = @intCast((raw >> @intCast(i * 2)) & 3);
            for (0..7) |h| {
                for (0..12) |n| {
                    try update(@intCast(n), sums, @intCast(h));
                    cases += 1;
                }
            }
        }
    }
    try equal(28_644, cases);
}

test "§9.3 a zero entry leaves future increments intact until return" {
    const sums = [_]u8{1};
    const state = joint.vector(0, sums, 1);
    const inside = joint.vector(0, sums, 0);
    try equal([_]u8{ 0, 1 }, inside);
    try expect(inside[1] != joint.project(state[1] -| 1, 0));
    try equal([_]u8{ 1, 0 }, joint.vector(1, sums, 0));
}

test "§9.5 equal totals split at an intervening client with a second decrement" {
    const left = 0x301;
    const right = 0x031;
    try equal(joint.observe(12, left, 2), joint.observe(12, right, 2));
    try equal(joint.observe(4, left, 1), joint.observe(4, right, 1));
    const a = joint.observe(4, left, 2);
    const b = joint.observe(4, right, 2);
    try equal(a[1], b[1]);
    try expect(a[2] != b[2]);
    try equal(a[3], b[3]);
}
