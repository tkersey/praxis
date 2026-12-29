const std = @import("std");
const p = @import("praxis");
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;

test "§6.4 follow a captured cell back to the same callback, then call its replacement" {
    for ([_]usize{ 6, 8 }) |result| {
        const checked = try p.check.context.CheckedProgram.admit(alloc, .{
            .signatures = &.{.{ .input = .bit, .output = .bit }},
            .blocks = &.{
                .{
                    .signature = 0,
                    .body = &.{
                        .{ .close = .{ .block = 1 } },
                        .{ .fresh = 1 },
                        .{ .close = .{ .block = 2, .capture = 2 } },
                        .{ .write = .{ 2, 3 } }, // cell points to its own reader
                        .{ .read = 2 },
                        .{ .call = .{ 5, 0 } },
                        .{ .read = 2 },
                        .{ .call = .{ 7, 0 } },
                    },
                    .result = result,
                },
                .{ .signature = 0, .body = &.{}, .result = 0 },
                .{
                    .signature = 0,
                    .capture = .{ .binding = 0 },
                    .body = &.{
                        .{ .read = 1 }, // pin the old callback before replacing it
                        .{ .close = .{ .block = 3, .capture = 0 } },
                        .{ .write = .{ 1, 3 } },
                        .{ .negate = 0 },
                        .{ .call = .{ 2, 5 } },
                    },
                    .result = 6,
                },
                .{ .signature = 0, .capture = .bit, .body = &.{}, .result = 1 },
            },
        }, .{});
        defer checked.deinit();
        for ([_]bool{ false, true }) |bit| {
            const guest = try p.run.context.Guest.start(alloc, checked, bit, .{
                .cells = 1,
                .closures = 4,
                .frames = 4,
                .values = 25,
            });
            defer guest.deinit();
            const expected = if (result == 6) bit else !bit;
            const steps = 9 + 2 * 6 + 2; // entry, two reader calls, two constant returns
            for (1..steps + 1) |step| {
                var fuel: usize = 1;
                try equal(if (step == steps) @as(?bool, expected) else null, try guest.pump(&fuel));
                try equal(0, fuel);
            }
        }
    }
}

test "§6.4 suspension preserves replies while saved and fresh reads choose different callbacks" {
    const Dialog = p.run.context.Dialog;
    const names = [_]Dialog.Name{ @splat('A'), @splat('B') };
    const checked = try p.check.context.CheckedProgram.admit(alloc, .{
        .operations = 2,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{
                .signature = 0,
                .body = &.{
                    .{ .close = .{ .block = 1, .capture = 0 } },
                    .{ .fresh = 1 },
                    .{ .close = .{ .block = 2, .capture = 2 } },
                    .{ .write = .{ 2, 3 } },
                    .{ .read = 2 },
                    .{ .call = .{ 5, 0 } },
                    .{ .call = .{ 5, 6 } }, // saved A
                    .{ .read = 2 },
                    .{ .call = .{ 8, 7 } }, // newest B
                },
                .result = 9,
            },
            .{ .signature = 0, .capture = .bit, .body = &.{
                .{ .xor_bits = .{ 0, 1 } },
                .{ .request = .{ .site = 1, .payload = 2 } },
            }, .result = 3 },
            .{ .signature = 0, .capture = .{ .binding = 0 }, .body = &.{
                .{ .close = .{ .block = 1, .capture = 0 } },
                .{ .write = .{ 1, 2 } },
                .{ .request = .{ .site = 0, .payload = 0 } },
                .{ .negate = 4 },
            }, .result = 5 },
        },
    }, .{});
    defer checked.deinit();
    for (0..16) |bits| {
        const input = bits & 1 != 0;
        const replies = [_]bool{ bits & 2 != 0, bits & 4 != 0, bits & 8 != 0 };
        const guest = try Dialog.start(alloc, checked, input, &names, .{});
        defer guest.deinit();
        const payloads = [_]bool{ input, !replies[0], replies[0] != replies[1] };
        var fuel: usize = 32;
        for ([_]usize{ 0, 0, 1 }, payloads, replies) |site, payload, answer| {
            const request = switch (try guest.pump(&fuel)) {
                .request => |r| r,
                else => return error.ExpectedRequest,
            };
            try equal(names[site], request.name);
            try equal(payload, request.payload);
            try std.testing.expect(try guest.reply(request, answer, &fuel));
        }
        try equal(Dialog.Progress{ .returned = replies[2] }, try guest.pump(&fuel));
    }
}

test "§6.1 callback cells preserve exact signatures and declared effects" {
    const d = p.data.context.calls;
    const Checked = p.check.context.CheckedProgram;
    const fails = std.testing.expectError;
    var signatures = [_]d.Signature{
        .{ .input = .bit, .output = .bit },
        .{ .input = .bit, .output = .bit, .requests = true },
    };
    var blocks = [_]d.Block{
        .{ .signature = 0, .body = &.{}, .result = 0 },
        .{ .signature = 1, .body = &.{}, .result = 0 },
    };
    var source = d.Program{ .signatures = &signatures, .blocks = blocks[0..1] };
    signatures[1].input = .{ .binding = 2 };
    try fails(error.InvalidSignature, Checked.admit(alloc, source, .{}));
    signatures[1].input = .bit;
    source.blocks = &blocks;
    blocks[1].capture = .{ .binding = 2 };
    try fails(error.InvalidSignature, Checked.admit(alloc, source, .{}));
    blocks[1].capture = null;

    blocks[0].body = &.{
        .{ .close = .{ .block = 0 } },
        .{ .fresh = 1 },
        .{ .close = .{ .block = 1 } },
        .{ .write = .{ 2, 3 } },
    };
    try fails(error.WrongSort, Checked.admit(alloc, source, .{}));
    signatures[1].requests = false;
    try fails(error.WrongSort, Checked.admit(alloc, source, .{}));
    signatures[1].requests = true;
    blocks[0].body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .fresh = 1 },
        .{ .read = 2 },
        .{ .call = .{ 3, 0 } },
    };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, source, .{}));
}
