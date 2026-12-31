const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const equal = std.testing.expectEqual;
const alloc = std.testing.allocator;
const steps = 4;
const stride = 10;
const max_width = @bitSizeOf(u256) / @bitSizeOf(u32);
const max_limbs = max_width * (max_width + 1) / 2 + steps * max_width;

fn width(value: u256) usize {
    return (256 - @as(usize, @clz(value)) + 31) / 32;
}

fn checkNumber(value: u256, digits: []const u32) !void {
    try equal(width(value), digits.len);
    var actual: u256 = 0;
    var it = std.mem.reverseIterator(digits);
    while (it.next()) |digit| actual = (actual << 32) | digit;
    try equal(value, actual);
}

fn admit(start: u256, moves: [steps]bool) !*const Checked {
    var body: [3 + max_width + stride * steps]d.Op = undefined;
    body[0] = .zero;
    const n = width(start);
    for (0..n) |i| {
        const low: u32 = @truncate(start >> @intCast((n - 1 - i) * 32));
        body[1 + i] = .{ .prepend = .{ .high = i + 1, .low = low } };
    }
    const cell = n + 2;
    const alias = cell + 1;
    body[cell - 1] = .{ .fresh = cell - 1 };
    body[alias - 1] = .{ .copy = cell };
    var result: usize = 0;
    for (moves, 0..) |increment, i| {
        const old = alias + 1 + i * stride;
        const new = old + 3;
        result = new + 1;
        body[old - 1 ..][0..stride].* = .{
            .{ .read = cell },
            if (increment) .{ .increment = old } else .{ .pred0 = old },
            .{ .write = .{ alias, old + 1 } },
            .{ .read = cell },
            .{ .odd = new },
            .{ .is_zero = new },
            .{ .pair = .{ .product = 0, .left = old, .right = new } },
            .{ .pair = .{ .product = 1, .left = new + 1, .right = new + 2 } },
            .{ .pair = .{ .product = 2, .left = new + 3, .right = new + 4 } },
            .{ .observe = new + 5 },
        };
    }
    return Checked.admit(alloc, .{
        .products = &.{
            .{ .left = .natural, .right = .natural },
            .{ .left = .bit, .right = .bit },
            .{ .left = .{ .record = 0 }, .right = .{ .record = 1 } },
        },
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{
            .signature = 0,
            .body = body[0 .. alias + stride * steps],
            .result = result,
        }},
    }, .{});
}

fn advance(run: *Dialog, cost: usize, chunk: usize) !Dialog.Event {
    var left = cost;
    for (0..cost) |_| {
        var fuel: usize = 0;
        try equal(Dialog.Event.paused, try run.pumpObserved(&fuel));
        fuel = chunk;
        const event = try run.pumpObserved(&fuel);
        try equal(chunk -| left, fuel);
        if (left <= chunk) return event;
        try equal(Dialog.Event.paused, event);
        left -= chunk;
    }
    return error.Stalled;
}

fn simulate(start: u256, mask: usize) !void {
    var moves: [steps]bool = undefined;
    for (&moves, 0..) |*move, i| move.* = mask >> @intCast(i) & 1 == 1;
    const program = try admit(start, moves);
    defer program.deinit();
    for ([_]usize{ 1, 5, 128 }) |chunk| {
        const run = try Dialog.start(alloc, program, false, &.{}, .{ .limbs = max_limbs });
        defer run.deinit();
        var value = start;
        const n = width(start);
        const setup = 3 + n * (n + 1) / 2;
        for (moves, 0..) |increment, i| {
            errdefer std.debug.print("chunk={d} step={d}\n", .{ chunk, i });
            const before = value;
            value = if (increment) value + 1 else value -| 1;
            const work = stride + @max(1, width(before), width(value));
            const cost = if (i == 0) setup + work else work;
            const event = try advance(run, cost, chunk);
            const pair = event.observed.record.left().record;
            const bits = event.observed.record.right().record;
            try checkNumber(before, pair.left().natural);
            try checkNumber(value, pair.right().natural);
            try equal(value % 2 == 1, bits.left().bit);
            try equal(value == 0, bits.right().bit);
        }
        try equal(value % 2 == 1, (try advance(run, 1, chunk)).returned);
    }
}

test "§6.2 aliased updates match whole naturals before and after every carry or borrow" {
    for (0..1 << steps) |mask| {
        errdefer std.debug.print("mask={b}\n", .{mask});
        for (0..max_width) |i| {
            const power = @as(u256, 1) << @intCast(32 * i);
            for ([_]u256{ power - 1, power, power + 1 }) |start| {
                errdefer std.debug.print("start={x}\n", .{start});
                try simulate(start, mask);
            }
        }
        try simulate(0x1040eab7_87654321_f11fedcb_ffffffff_ffffffff, mask);
    }
}
