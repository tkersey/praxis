const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const names = [_]Dialog.Name{ @splat('I'), @splat('O'), @splat('F') };

const outer = [_]d.Op{
    .{ .close = .{ .block = 1 } },
    .{ .close = .{ .block = 5 } },
    .{ .close = .{ .block = 6 } },
    .{ .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 3 } },
};
const inner = [_]d.Op{
    .{ .close = .{ .block = 2 } },
    .{ .close = .{ .block = 3 } },
    .{ .close = .{ .block = 4, .capture = 0 } },
    .{ .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 3 } },
};
const blocks = [_]d.Block{
    .{ .signature = 0, .body = &outer, .result = 4 },
    .{ .signature = 1, .body = &inner, .result = 4 },
    .{ .signature = 2, .body = &.{ .{ .perform = 0 }, .{ .fresh = 1 } }, .result = 2 },
    .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = 0, .payload = 0, .repeatable = true } }},
        .result = 1,
    },
    .{ .signature = 3, .capture = .bit, .body = &.{
        .{ .read = 0 },
        .{ .perform = 2 },
        .{ .xor_bits = .{ 1, 3 } },
    }, .result = 4 },
    .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = 1, .payload = 0, .repeatable = true } }},
        .result = 1,
    },
    .{ .signature = 0, .body = &.{.{ .request = .{ .site = 2, .payload = 0 } }}, .result = 1 },
};
const source = d.Program{
    .operations = names.len,
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        .{ .input = .bit, .output = .cell, .performs = true },
        .{ .input = .cell, .output = .bit, .performs = true },
    },
    .blocks = &blocks,
};

fn request(guest: *Dialog, site: usize, payload: bool) !Dialog.Request {
    var fuel: usize = 128;
    const event = try guest.pump(&fuel);
    try std.testing.expect(event == .request);
    const r = event.request;
    try equal(names[site], r.name);
    try equal(payload, r.payload);
    return r;
}

fn reply(guest: *Dialog, site: usize, payload: bool, bit: bool) !void {
    var fuel: usize = 1;
    try std.testing.expect(try guest.reply(try request(guest, site, payload), bit, &fuel));
}

fn finish(guest: *Dialog, bit: bool) !void {
    try reply(guest, 2, !bit, bit);
    var fuel: usize = 8;
    try equal(Dialog.Progress{ .returned = bit }, try guest.pump(&fuel));
}

test "§6.3 deep returns run once outside each delimiter across nested captures" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    const direct = try Dialog.start(alloc, program, true, &names, .{});
    defer direct.deinit();
    try reply(direct, 0, true, false);
    try reply(direct, 1, false, true);
    try finish(direct, true);

    const original = try Dialog.start(alloc, program, true, &names, .{});
    defer original.deinit();
    const body = try original.capture(try request(original, 0, true));
    for ([_]bool{ false, true }) |cell| {
        const returning = try body.fork(alloc, cell, .{});
        defer returning.deinit();
        const suspended = try returning.capture(try request(returning, 1, cell));
        for ([_]bool{ false, true }) |bit| {
            const branch = try suspended.fork(alloc, bit, .{});
            defer branch.deinit();
            try finish(branch, bit);
        }
    }
}

test "§6.3 a return clause accepts the body result and needs its caller's effects" {
    var changed = blocks;
    var program = source;
    program.blocks = &changed;
    var code = inner;
    changed[1].body = &code;
    code[3].handle.on_return = 2; // Bit -> Bit cannot consume the body cell.
    try std.testing.expectError(error.WrongSort, Checked.admit(alloc, program, .{}));
    changed = blocks;
    code = outer;
    changed[0].body = &code;
    code[3].handle.on_return = 1; // The outer installation is gone at return.
    try std.testing.expectError(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
}

test "a transferred body reuses its frame for the return clause or stays pending" {
    const program = try Checked.admit(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 3 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 3 } },
            }, .result = 4 },
            .{ .signature = 0, .body = &.{}, .result = 0, .branch = .{ .when = 0, .target = 2 } },
            .{ .signature = 0, .body = &.{.{ .negate = 0 }}, .result = 1 },
            .{ .signature = 0, .body = &.{ .{ .negate = 0 }, .{ .copy = 1 } }, .result = 2 },
        },
    }, .{});
    defer program.deinit();
    const Guest = p.run.context.Guest;
    const small = try Guest.start(alloc, program, true, .{ .frames = 2, .values = 7 });
    defer small.deinit();
    var fuel: usize = 6;
    try equal(null, try small.pump(&fuel));
    for (0..2) |_| {
        fuel = 1;
        try std.testing.expectError(error.NoSpace, small.pump(&fuel));
        try equal(0, fuel);
    }
    const exact = try Guest.start(alloc, program, true, .{ .frames = 2, .values = 8 });
    defer exact.deinit();
    fuel = 11;
    try equal(true, try exact.pump(&fuel));
    try equal(0, fuel);
}
