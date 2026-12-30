const std = @import("std");

pub const returns = 12;

fn probes(initial: u8, h: u8) u16 {
    std.debug.assert(h <= returns);
    var n = initial;
    var answers: u16 = n % 2;
    for (0..h) |_| {
        const compensate = n == 0;
        n -|= 1;
        answers = (answers << 1) | (n % 2);
        if (compensate) n += 1;
    }
    return answers;
}

pub fn observe(comptime width: usize, flags: u12, h: u8) [1 + returns / width]u16 {
    comptime std.debug.assert(returns % width == 0);
    var answers: [1 + returns / width]u16 = undefined;
    var pending = flags;
    var value: u8 = 0;
    answers[0] = probes(value, h);
    for (answers[1..]) |*answer| {
        for (0..width) |_| {
            if (pending & 1 != 0) value += 1;
            pending >>= 1;
        }
        answer.* = probes(value, h);
    }
    return answers;
}

pub fn project(n: u8, h: u8) u8 {
    return if (n < h) n else h + (n - h) % 2;
}

pub fn vector(initial: u8, sums: anytype, h: u8) [1 + sums.len]u8 {
    var values: [1 + sums.len]u8 = undefined;
    var n = initial;
    values[0] = project(n, h);
    for (sums, values[1..]) |sum, *value| {
        n += sum;
        value.* = project(n, h);
    }
    return values;
}

pub fn count(comptime width: usize, h: u8) usize {
    comptime std.debug.assert(returns % width == 0);
    std.debug.assert(h <= returns);
    var suffix: [returns + 1]usize = @splat(1);
    for (0..returns / width) |depth| {
        var row: [returns + 1]usize = undefined;
        for (&row, 0..) |*value, t| {
            const parities: usize = @min(2, width + 1 -| t);
            value.* = parities << @intCast(depth);
            for (0..@min(t, width + 1)) |s| value.* += suffix[t - s];
        }
        suffix = row;
    }
    return suffix[h];
}
