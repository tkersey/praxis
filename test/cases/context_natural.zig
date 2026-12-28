const std = @import("std");
const Natural = @import("praxis").run.context.Natural;
const equal = std.testing.expectEqual;
const limbs = std.testing.expectEqualSlices;
const reject = std.testing.expectError;

fn encode(buf: *[4]u32, n: u128) []const u32 {
    var value = n;
    var len: usize = 0;
    while (value != 0) : (value >>= 32) {
        buf[len] = @truncate(value);
        len += 1;
    }
    return buf[0..len];
}

fn check(op: Natural.Op, n: u128) !void {
    var source: [4]u32 = @splat(0);
    var oracle: [4]u32 = undefined;
    var scratch: [4]u32 = undefined;
    const input = encode(&source, n);
    const saved = source;
    const expected = encode(&oracle, switch (op) {
        .increment => n + 1,
        .pred0 => n -| 1,
    });
    const steps = @max(1, input.len, expected.len);
    if (expected.len != 0) {
        var short = try Natural.start(op, input, scratch[0 .. expected.len - 1]);
        var fuel = steps;
        try reject(error.ShortOutput, short.pump(&fuel));
        try equal(saved, source);
        try reject(error.Finished, short.pump(&fuel));
    }
    for (0..steps + 1) |split| {
        errdefer std.debug.print("{s}({x}) split at {d}\n", .{ @tagName(op), n, split });
        @memset(&scratch, 0xdeadbeef);
        var cursor = try Natural.start(op, input, scratch[0..expected.len]);
        var fuel = split;
        var result = try cursor.pump(&fuel);
        try equal(0, fuel);
        if (split < steps) {
            try std.testing.expect(result == null);
            try std.testing.expect(try cursor.pump(&fuel) == null);
            fuel = steps - split + 1;
            result = try cursor.pump(&fuel);
            try equal(1, fuel);
        }
        try limbs(u32, expected, result orelse return error.MissingResult);
        try equal(saved, source);
        try reject(error.Finished, cursor.pump(&fuel));
    }
}

test "§6.2 natural steps match whole integers at every pause, including exact shrinking fits" {
    for ([_]Natural.Op{ .increment, .pred0 }) |op| {
        for (0..128) |bit| {
            const power = @as(u128, 1) << @intCast(bit);
            try check(op, power - 1);
            try check(op, power);
        }
        try check(op, 0x12345678_deadbeef_01234567_ffffffff);
    }
}

test "a long carry and its inverse can pause after each limb" {
    const ones: [512]u32 = @splat(std.math.maxInt(u32));
    const zeros: [ones.len]u32 = @splat(0);
    const power = zeros ++ [_]u32{1};
    var scratch: [power.len]u32 = undefined;
    for ([_]Natural.Op{ .increment, .pred0 }) |op| {
        const input: []const u32 = if (op == .increment) &ones else &power;
        const expected: []const u32 = if (op == .increment) &power else &ones;
        var cursor = try Natural.start(op, input, scratch[0..expected.len]);
        for (0..power.len) |i| {
            var fuel: usize = 1;
            const result = try cursor.pump(&fuel);
            try equal(0, fuel);
            if (i == ones.len) {
                try limbs(u32, expected, result orelse return error.MissingResult);
            } else try std.testing.expect(result == null);
        }
    }
}

test "reject high zero limbs and overlapping scratch without consuming the source" {
    var storage = [_]u32{ 1, 2, 3, 4 };
    const saved = storage;
    for ([_]Natural.Op{ .increment, .pred0 }) |op| {
        try reject(error.InvalidNatural, Natural.start(op, &.{0}, &storage));
        try reject(error.InvalidNatural, Natural.start(op, &.{ 9, 0 }, &storage));
        try reject(error.Overlap, Natural.start(op, &storage, &storage));
        try reject(error.Overlap, Natural.start(op, storage[0..2], storage[1..]));
        try reject(error.Overlap, Natural.start(op, storage[1..], storage[0..2]));
        try equal(saved, storage);
        _ = try Natural.start(op, storage[0..2], storage[2..]);
    }
}

test "a paused carry can run out of room and restart on the same source" {
    const max = std.math.maxInt(u32);
    var words = [_]u32{ 8, 9, 10, 11, max, max };
    const input = words[4..];
    var first = try Natural.start(.increment, input, words[0..2]);
    var fuel: usize = 2;
    try std.testing.expect(try first.pump(&fuel) == null);
    try equal(0, fuel);
    fuel = 2;
    try reject(error.ShortOutput, first.pump(&fuel));
    try equal(1, fuel);
    try reject(error.Finished, first.pump(&fuel));
    try equal(1, fuel);
    try limbs(u32, &.{ 10, 11, max, max }, words[2..]);

    var retry = try Natural.start(.increment, input, words[0..4]);
    fuel = 4;
    try limbs(u32, &.{ 0, 0, 1 }, (try retry.pump(&fuel)).?);
    try equal(1, fuel);
    try limbs(u32, &.{ 0, 0, 1, 11, max, max }, &words);
}
