const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;

fn layer(comptime body: usize, comptime invert: bool) d.Block {
    return .{ .signature = 1, .body = &.{
        .{ .literal = invert },
        .{ .close = .{ .block = 6, .capture = 1 } },
        .{ .close = .{ .block = body } },
        .{ .handle = .{ .body = 3, .argument = 0, .clause = 2 } },
    }, .result = 4 };
}

fn advance(guest: *Dialog, stepped: bool, steps: usize) !Dialog.Progress {
    var fuel = steps;
    if (stepped) {
        for (1..steps) |_| {
            fuel = 1;
            try std.testing.expect(try guest.pump(&fuel) == .paused);
            try equal(0, fuel);
        }
        fuel = 1;
    }
    const progress = try guest.pump(&fuel);
    try equal(0, fuel);
    return progress;
}

fn example() !*const p.check.context.CheckedProgram {
    return p.check.context.CheckedProgram.admit(alloc, .{
        .operations = 2,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 7 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
            }, .result = 3 },
            layer(2, true),
            layer(3, false),
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 4 } },
                .{ .call = .{ 1, 0 } },
                .{ .perform = 2 },
            }, .result = 3 },
            .{
                .signature = 1,
                .body = &.{.{ .literal = true }},
                .result = 0,
                .branch = .{ .when = 1, .target = 5 },
            },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{ .signature = 1, .capture = .bit, .body = &.{
                .{ .xor_bits = .{ 0, 1 } },
                .{ .request = .{ .site = 0, .payload = 2 } },
                .{ .perform = 3 },
                .{ .xor_bits = .{ 4, 1 } },
            }, .result = 5 },
            .{
                .signature = 0,
                .body = &.{.{ .request = .{ .site = 1, .payload = 0 } }},
                .result = 1,
            },
        },
    }, .{});
}

test "§6.3 suspended clauses run outside their own installation and resume deeply" {
    const checked = try example();
    defer checked.deinit();
    const names = [_]Dialog.Name{ @splat('L'), @splat('O') };
    for ([_]bool{ false, true }) |stepped| {
        for (0..128) |bits| {
            var payload = bits & 1 != 0;
            var replies = bits >> 1;
            const guest = try Dialog.start(alloc, checked, payload, &names, .{});
            defer guest.deinit();
            for ([_]usize{ 18, 9 }) |first| {
                const answers = [_]bool{ replies & 1 != 0, replies & 2 != 0, replies & 4 != 0 };
                const inputs = [_]bool{ payload, !answers[0], answers[1] };
                for ([_]usize{
                    first,
                    3,
                    2,
                }, [_]usize{
                    0,
                    0,
                    1,
                }, inputs, answers) |steps, site, input, answer| {
                    const request = switch (try advance(guest, stepped, steps)) {
                        .request => |r| r,
                        else => return error.ExpectedRequest,
                    };
                    try equal(names[site], request.name);
                    try equal(input, request.payload);
                    var fuel: usize = 1;
                    try std.testing.expect(try guest.reply(request, answer, &fuel));
                    try equal(0, fuel);
                }
                payload = !answers[2];
                replies >>= 3;
            }
            try equal(Dialog.Progress{ .returned = payload }, try advance(guest, stepped, 9));
        }
    }
}
