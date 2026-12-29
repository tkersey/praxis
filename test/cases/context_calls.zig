const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const CheckedProgram = p.check.context.CheckedProgram;
const Guest = p.run.context.Guest;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;

const unary: d.Signature = .{ .input = .bit, .output = .bit };

const aliases = [_]d.Op{
    .{ .literal = false },
    .{ .close = .{ .block = 1 } },
    .{ .call = .{ 2, 1 } }, // f
    .{ .copy = 3 }, // alias of f
    .{ .call = .{ 2, 1 } }, // g
    .{ .call = .{ 3, 1 } }, // x = f(false)
    .{ .call = .{ 5, 1 } }, // g(false) must leave f alone
    .{ .call = .{ 4, 1 } }, // y = alias(false)
    .{ .xor_bits = .{ 6, 8 } },
    .{ .both = .{ 0, 9 } }, // b and (x != y)
};

test "§4.3 two calls through aliases share state while a second factory result is independent" {
    for ([_]bool{ false, true }) |toggles| {
        const factory: d.Block = .{
            .signature = 1,
            .body = &.{
                if (toggles) .{ .fresh = 0 } else .{ .copy = 0 },
                .{ .close = .{ .block = 2, .capture = 1 } },
            },
            .result = 2,
        };
        const thunk: d.Block = .{
            .signature = 0,
            .capture = if (toggles) .cell else .bit,
            .body = if (toggles) &.{
                .{ .read = 1 },
                .{ .negate = 2 },
                .{ .write = .{ 1, 3 } },
            } else &.{.{ .copy = 1 }},
            .result = 2,
        };
        for ([_]usize{ 6, 7, 8, 10 }) |slot| {
            const checked = try CheckedProgram.admit(alloc, .{
                .signatures = &.{ unary, .{ .input = .bit, .output = .{ .function = 0 } } },
                .blocks = &.{
                    .{ .signature = 0, .body = &aliases, .result = slot },
                    factory,
                    thunk,
                },
            }, .{});
            defer checked.deinit();
            const steps = aliases.len + 1 + 2 * (factory.body.len + 1) + 3 * (thunk.body.len + 1);
            for ([_]bool{ false, true }) |bit| {
                const expected = switch (slot) {
                    6, 7 => false,
                    8 => toggles,
                    else => bit and toggles,
                };
                for ([_]bool{ false, true }) |stepped| {
                    const guest = try Guest.start(alloc, checked, bit, .{});
                    defer guest.deinit();
                    var fuel: usize = 0;
                    if (stepped) {
                        for (1..steps) |_| {
                            try equal(@as(?bool, null), try guest.pump(&fuel));
                            fuel = 1;
                            try equal(@as(?bool, null), try guest.pump(&fuel));
                            try equal(0, fuel);
                        }
                    }
                    fuel = if (stepped) 2 else steps + 1;
                    try equal(@as(?bool, expected), try guest.pump(&fuel));
                    try equal(1, fuel);
                    try std.testing.expectError(error.Finished, guest.pump(&fuel));
                    try equal(1, fuel);
                }
            }
        }
    }
}

test "§13.4 an infinite guest yields while another descends and unwinds 100,000 calls" {
    const depth = 100_000;
    const blocks = try alloc.alloc(d.Block, depth + 1);
    defer alloc.free(blocks);
    const bodies = try alloc.alloc([3]d.Op, depth);
    defer alloc.free(bodies);
    for (bodies, 0..) |*body, i| {
        body.* = .{
            .{ .close = .{ .block = i + 1 } },
            .{ .call = .{ 1, 0 } },
            if (i == 0) .{ .copy = 2 } else .{ .negate = 2 },
        };
        blocks[i] = .{ .signature = 0, .body = body, .result = 3 };
    }
    blocks[depth] = .{ .signature = 0, .body = &.{}, .result = 0 };
    const checked = try CheckedProgram.admit(alloc, .{
        .signatures = &.{unary},
        .blocks = blocks,
    }, .{});
    defer checked.deinit();
    const guest = try Guest.start(alloc, checked, false, .{
        .frames = depth + 1,
        .values = 4 * depth + 1,
        .closures = depth,
        .cells = 0,
    });
    defer guest.deinit();

    {
        const loop = try CheckedProgram.admit(alloc, .{
            .signatures = &.{unary},
            .blocks = &.{.{
                .signature = 0,
                .body = &.{},
                .result = 0,
                .branch = .{ .when = 0, .target = 0 },
            }},
        }, .{});
        defer loop.deinit();
        const spinning = try Guest.start(alloc, loop, true, .{
            .frames = 1,
            .values = 1,
            .closures = 0,
            .cells = 0,
        });
        defer spinning.deinit();
        for (0..3 * depth / 32) |_| {
            var other: usize = 3;
            try equal(@as(?bool, null), try spinning.pump(&other));
            try equal(0, other);
            var fuel: usize = 32;
            try equal(@as(?bool, null), try guest.pump(&fuel));
            try equal(0, fuel);
        }
    }
    var fuel: usize = depth + 1;
    try equal(@as(?bool, true), try guest.pump(&fuel));
    try equal(0, fuel);
}

test "§6.2 every scheduled prefix preserves the remaining calls and single return" {
    for (0..128) |seed| {
        var body: [10]d.Op = undefined;
        body[0] = .{ .fresh = 0 };
        body[1] = .{ .close = .{ .block = 1, .capture = 1 } };
        body[2] = .{ .close = .{ .block = 2, .capture = 2 } };
        var steps: usize = body.len + 1;
        for (body[3..], 0..) |*op, i| {
            const via = (seed >> @intCast(i)) & 1 != 0;
            op.* = .{ .call = .{ if (via) 3 else 2, 0 } };
            steps += if (via) @as(usize, 6) else 4;
        }
        const checked = try CheckedProgram.admit(alloc, .{
            .signatures = &.{unary},
            .blocks = &.{
                .{ .signature = 0, .body = &body, .result = body.len },
                .{ .signature = 0, .capture = .cell, .body = &.{
                    .{ .read = 1 }, .{ .negate = 2 }, .{ .write = .{ 1, 3 } },
                }, .result = 3 },
                .{
                    .signature = 0,
                    .capture = .{ .function = 0 },
                    .body = &.{.{ .call = .{ 1, 0 } }},
                    .result = 2,
                },
            },
        }, .{});
        defer checked.deinit();
        for ([_]bool{ false, true }) |bit| {
            const guest = try Guest.start(alloc, checked, bit, .{
                .closures = 2,
                .cells = 1,
                .frames = 3,
                .values = 19,
            });
            defer guest.deinit();
            var remaining = steps;
            var schedule = seed;
            while (remaining > 0) {
                schedule = (schedule * 17 + 5) % 256;
                var fuel = schedule % 8;
                const spent = @min(remaining, fuel);
                const observed = try guest.pump(&fuel);
                remaining -= spent;
                try equal(schedule % 8 - spent, fuel);
                try equal(if (remaining == 0) @as(?bool, !bit) else null, observed);
            }
            var extra: usize = 2;
            try std.testing.expectError(error.Finished, guest.pump(&extra));
            try equal(2, extra);
        }
    }
}
