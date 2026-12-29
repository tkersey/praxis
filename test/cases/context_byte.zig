const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const names = [_]Dialog.Name{ @splat('S'), @splat('C'), @splat('B'), @splat('R'), @splat('I') };

const caller = [_]d.Op{
    .{ .close = .{ .block = 1 } },
    .{ .close = .{ .block = 2 } },
    .{ .close = .{ .block = 3 } },
    .{
        .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 3, .allow_shallow = true },
    },
} ++ projections ++ [_]d.Op{.{ .literal = false }};
const projections = blk: {
    var ops: [16]d.Op = undefined;
    for (0..8) |i| {
        ops[2 * i] = .{ .bit_at = .{ .value = 4, .index = @intCast(i) } };
        ops[2 * i + 1] = .{ .request = .{ .site = 4, .payload = 5 + 2 * i } };
    }
    break :blk ops;
};

fn source(comptime repeatable: bool) d.Program {
    return .{
        .operations = names.len,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .byte, .requests = true },
            .{ .input = .byte, .output = .byte, .requests = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &caller, .result = caller.len },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{
                    .request = .{
                        .site = 0,
                        .payload = 0,
                        .repeatable = repeatable,
                        .computation = 1,
                    },
                },
                .{ .request = .{ .site = 2, .payload = 2 } },
                .{ .byte = 42 },
            }, .result = 4 },
            .{
                .signature = 0,
                .body = &.{.{ .request = .{ .site = 1, .payload = 0 } }},
                .result = 1,
            },
            .{ .signature = 2, .body = &.{
                .{ .bit_at = .{ .value = 0, .index = 3 } },
                .{ .request = .{ .site = 3, .payload = 1 } },
                .{ .byte = 99 },
            }, .result = 3 },
        },
    };
}

fn next(guest: *Dialog, site: usize) !Dialog.Request {
    var fuel: usize = 128;
    const event = try guest.pump(&fuel);
    try expect(event == .request);
    const request = event.request;
    try equal(names[site], request.name);
    return request;
}

fn observe(guest: *Dialog, site: usize) !bool {
    const request = try next(guest, site);
    var fuel: usize = 1;
    try expect(try guest.reply(request, true, &fuel));
    return request.payload;
}

fn finish(guest: *Dialog, shallow: bool, compute: bool) !void {
    if (compute) try equal(false, try observe(guest, 1));
    try equal(true, try observe(guest, 2)); // the reply slot gets true on both paths
    if (!shallow) try equal(true, try observe(guest, 3)); // bit 3 of the raw 42
    try checkResult(guest, if (shallow) 42 else 99);
}

fn checkResult(guest: *Dialog, expected: u8) !void {
    var result: u8 = 0;
    for (0..8) |i| {
        if (try observe(guest, 4)) result |= @as(u8, 1) << @intCast(i);
    }
    try equal(expected, result);
    var fuel: usize = 4;
    try equal(Dialog.Progress{ .returned = false }, try guest.pump(&fuel));
}

test "E1 observe 42 or 99 before equal final answers across all eight resume modes" {
    const linear = try Checked.admit(alloc, source(false), .{});
    defer linear.deinit();
    const multi = try Checked.admit(alloc, source(true), .{});
    defer multi.deinit();
    const original = try Dialog.start(alloc, multi, false, &names, .{});
    defer original.deinit();
    const trial = try original.capture(try next(original, 0));
    for (0..4) |mode| {
        const shallow = mode & 1 != 0;
        const compute = mode & 2 != 0;
        const reply: Dialog.Reply = if (compute) .{ .compute = false } else .{ .value = true };
        const guest = try Dialog.start(alloc, linear, false, &names, .{});
        defer guest.deinit();
        const start = try next(guest, 0);
        try fails(error.OneShot, guest.capture(start));
        var fuel: usize = 1;
        try expect(if (shallow) try guest.replyShallow(start, reply, &fuel) else if (compute)
            try guest.replyWith(start, false, &fuel)
        else
            try guest.reply(start, true, &fuel));
        try fails(error.NotWaiting, guest.reply(start, true, &fuel));
        try finish(guest, shallow, compute);
        for (0..2) |_| {
            const branch = if (shallow) try trial.forkShallow(alloc, reply, .{}) else if (compute)
                try trial.forkWith(alloc, false, null, .{})
            else
                try trial.fork(alloc, true, .{});
            defer branch.deinit();
            try finish(branch, shallow, compute);
        }
    }
}

test "observe every unsigned byte at all eight positions" {
    var program = source(false);
    var blocks = program.blocks[0..4].*;
    var code = caller;
    blocks[0].body = &code;
    program.blocks = &blocks;
    for (0..256) |n| {
        code[3] = .{ .byte = @intCast(n) };
        const checked = try Checked.admit(alloc, program, .{});
        defer checked.deinit();
        const guest = try Dialog.start(alloc, checked, false, &names, .{});
        defer guest.deinit();
        try checkResult(guest, @intCast(n));
    }
}

test "a bit cannot be projected and a byte cannot be sent as a bit" {
    var program = source(false);
    var blocks = program.blocks[0..4].*;
    var code = caller;
    blocks[0].body = &code;
    program.blocks = &blocks;
    code[4].bit_at.value = 0;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    code = caller;
    code[5].request.payload = 4;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
}

test "E1 supply the prefix 101 once and add a different byte in each resumed suffix" {
    const code = [_]d.Op{
        .{ .request = .{ .site = 0, .payload = 0 } },
        .{ .bit_at = .{ .value = 1, .index = 0 } },
        .{ .request = .{ .site = 1, .payload = 2, .repeatable = true } },
        .{ .add_bytes = .{ 1, 3 } },
    } ++ projections ++ [_]d.Op{.{ .literal = false }};
    const program = try Checked.admit(alloc, .{
        .replies = &.{ .byte, .byte, .bit, .bit, .bit },
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{ .signature = 0, .body = &code, .result = code.len }},
    }, .{});
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, .{});
    defer guest.deinit();
    const prefix = try next(guest, 0);
    try equal(d.ReplyKind.byte, prefix.reply_kind);
    var fuel: usize = 1;
    try expect(try guest.respond(prefix, .{ .byte = 101 }, &fuel));
    try equal(0, fuel);
    const pending = try next(guest, 1);
    try equal(d.ReplyKind.byte, pending.reply_kind);
    try expect(pending.payload); // bit zero of the supplied prefix
    fuel = 1;
    try fails(error.WrongSort, guest.reply(pending, true, &fuel));
    try equal(1, fuel);
    try equal(pending, (try guest.pump(&fuel)).request);

    const trial = try guest.capture(pending);
    try fails(error.WrongSort, trial.fork(alloc, true, .{}));
    for ([_]u8{
        10,
        20,
        0,
        154,
        155,
        255,
        10,
    }, [_]?u8{
        111,
        121,
        101,
        255,
        null,
        null,
        111,
    }) |byte, expected| {
        const branch = try trial.forkReply(alloc, .{ .byte = byte }, null, .{});
        defer branch.deinit();
        if (expected) |result| {
            try checkResult(branch, result);
        } else {
            fuel = 128;
            try fails(error.Overflow, branch.pump(&fuel));
        }
    }
}

test "the admitted site determines both literal and computed response types" {
    var kinds = [_]d.ReplyKind{ .byte, .bit, .bit, .bit, .bit };
    var input = source(true);
    var blocks = input.blocks[0..4].* ++ [_]d.Block{.{
        .signature = 1,
        .body = &.{.{ .byte = 217 }},
        .result = 1,
    }};
    var body = blocks[1].body[0..2].*;
    blocks[1].body = &body;
    blocks[1].result = 2;
    input.blocks = &blocks;
    input.replies = &kinds;
    try fails(error.InvalidImports, Checked.admit(alloc, input, .{}));
    input.operations = 0;
    try fails(error.TooLarge, Checked.admit(alloc, input, .{ .imports = 4 }));
    try fails(error.WrongSort, Checked.admit(alloc, input, .{}));
    body[0].close.block = 4;
    const checked = try Checked.admit(alloc, input, .{});
    defer checked.deinit();
    kinds[0] = .bit;
    try equal(d.ReplyKind.byte, checked.replyKind(0).?);
    try equal(null, checked.replyKind(kinds.len));
    const guest = try Dialog.start(alloc, checked, false, &names, .{});
    defer guest.deinit();
    const request = try next(guest, 0);
    var forged = request;
    forged.reply_kind = .bit;
    var fuel: usize = 1;
    try fails(error.WrongRequest, guest.reply(forged, true, &fuel));
    try fails(error.WrongSort, guest.replyShallow(request, .{ .value = true }, &fuel));
    try equal(1, fuel);
    const trial = try guest.capture(request);
    try fails(error.WrongSort, trial.forkShallow(alloc, .{ .value = false }, .{}));
    for ([_]Dialog.Reply{ .{
        .compute = true,
    }, .{ .byte = 13 } }, [_]u8{ 217, 13 }) |response, expected| {
        const branch = try trial.forkShallow(alloc, response, .{});
        defer branch.deinit();
        try checkResult(branch, expected);
    }
}
