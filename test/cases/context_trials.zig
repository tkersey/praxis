const std = @import("std");
const p = @import("praxis");
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const names = [_]Dialog.Name{ @splat('P'), @splat('T'), @splat('S') };

fn advance(guest: *Dialog, budget: usize) !Dialog.Progress {
    for (0..128) |_| {
        var fuel = budget;
        const progress = try guest.pump(&fuel);
        if (progress != .paused) return progress;
        try equal(0, fuel);
    }
    return error.MissingBoundary;
}

fn request(guest: *Dialog, site: usize, budget: usize) !Dialog.Request {
    const pending = switch (try advance(guest, budget)) {
        .request => |r| r,
        else => return error.ExpectedRequest,
    };
    try equal(names[site], pending.name);
    try equal(false, pending.payload);
    return pending;
}

fn finish(
    guest: *Dialog,
    own: Dialog.Request,
    other: Dialog.Request,
    cell: bool,
    answer: bool,
    budget: usize,
) !void {
    var fuel: usize = 1;
    try fails(error.WrongRequest, guest.reply(other, answer, &fuel));
    try expect(try guest.reply(own, answer, &fuel));
    try equal(Dialog.Progress{ .returned = cell != answer }, try advance(guest, budget));
}

test "E1 reuse one captured prefix with shared aliases inside each isolated branch" {
    const program = try p.check.context.CheckedProgram.admit(alloc, .{
        .operations = 3,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit },
        },
        .blocks = &.{
            .{
                .signature = 0,
                .body = &.{
                    .{ .request = .{ .site = 0, .payload = 0 } },
                    .{ .fresh = 1 },
                    .{ .close = .{ .block = 2, .capture = 2 } },
                    .{ .close = .{ .block = 1, .capture = 3 } },
                    .{ .call = .{ 4, 0 } },
                    .{ .read = 2 }, // caller observes the writer's cell after both branches wrote
                    .{ .xor_bits = .{ 5, 6 } },
                },
                .result = 7,
            },
            .{ .signature = 0, .capture = .{ .function = 1 }, .body = &.{
                .{ .request = .{ .site = 1, .payload = 0, .repeatable = true } },
                .{ .call = .{ 1, 2 } },
                .{ .request = .{ .site = 2, .payload = 0 } },
            }, .result = 4 },
            .{ .signature = 1, .capture = .cell, .body = &.{
                .{ .read = 1 },
                .{ .xor_bits = .{ 0, 2 } },
                .{ .write = .{ 1, 3 } },
            }, .result = 3 },
        },
    }, .{});
    defer program.deinit();
    for ([_]usize{ 1, 128 }) |budget| {
        for (0..16) |bits| {
            const prefix = bits & 1 != 0;
            const first = bits & 2 != 0;
            const original = try Dialog.start(alloc, program, false, &names, .{});
            defer original.deinit();
            var fuel: usize = 1;
            try expect(try original.reply(try request(original, 0, budget), prefix, &fuel));
            const stop = try request(original, 1, budget);
            const trial = try original.capture(stop);
            fuel = 1;
            try fails(error.Captured, original.pump(&fuel));
            try fails(error.Captured, original.reply(stop, first, &fuel));

            const a = try trial.fork(alloc, first, .{});
            defer a.deinit();
            const ar = try request(a, 2, budget);
            const b = try trial.fork(alloc, !first, .{});
            defer b.deinit();
            const br = try request(b, 2, budget);
            try expect(ar.occurrence != br.occurrence);
            try finish(a, ar, br, prefix != first, bits & 4 != 0, budget);
            try finish(b, br, ar, prefix != !first, bits & 8 != 0, budget);
        }
    }
}
