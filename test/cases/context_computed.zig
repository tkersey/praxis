const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const Checked = p.check.context.CheckedProgram;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;
const expect = std.testing.expect;
const names = [_]Dialog.Name{ @splat('s'), @splat('D'), @splat('X'), @splat('r') };

const body = [_]d.Op{
    .{ .close = .{ .block = 2, .capture = 0 } },
    .{ .request = .{ .site = 0, .payload = 0, .computation = 1, .repeatable = true } },
    .{ .request = .{ .site = 3, .payload = 2 } },
};

const blocks = [_]d.Block{
    .{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .close = .{ .block = 3 } },
        .{ .close = .{ .block = 4 } },
        .{
            .handle = .{
                .body = 1,
                .argument = 0,
                .clause = 2,
                .successors = .{ .first = 3, .count = 1 },
            },
        },
    }, .result = 4 },
    .{ .signature = 1, .body = &body, .result = 2 },
    .{ .signature = 1, .capture = .bit, .body = &.{
        .{ .xor_bits = .{ 0, 1 } },
        .{ .perform = 2 },
        .{ .negate = 3 },
    }, .result = 4 },
    .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = 1, .payload = 0, .repeatable = true } }},
        .result = 1,
    },
    .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = 2, .payload = 0, .repeatable = true } }},
        .result = 1,
    },
};

const source = d.Program{
    .operations = names.len,
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
    },
    .blocks = &blocks,
};

fn advance(guest: *Dialog) !Dialog.Progress {
    for (0..96) |_| {
        var fuel: usize = 1;
        const step = try guest.pump(&fuel);
        try equal(0, fuel);
        if (step != .paused) return step;
    }
    return error.MissingBoundary;
}

fn request(guest: *Dialog, site: usize, payload: bool) !Dialog.Request {
    const r = (try advance(guest)).request;
    try equal(names[site], r.name);
    try equal(payload, r.payload);
    return r;
}

fn finish(guest: *Dialog, answer: bool) !void {
    const observed = try request(guest, 3, answer);
    var fuel: usize = 1;
    try fails(error.NoComputation, guest.replyWith(observed, true, &fuel));
    try expect(try guest.reply(observed, !answer, &fuel));
    try equal(Dialog.Progress{ .returned = answer }, try advance(guest));
}

test "§5.3 start a reply computation exactly once under the restored receiver" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    for (0..8) |bits| {
        const prefix = bits & 1 != 0;
        const input = bits & 2 != 0;
        const response = bits & 4 != 0;
        const guest = try Dialog.start(alloc, program, prefix, &names, .{});
        defer guest.deinit();
        const start = try request(guest, 0, prefix);
        var fuel: usize = 0;
        try expect(!try guest.replyWith(start, !input, &fuel));
        try equal(start, (try guest.pump(&fuel)).request);
        fuel = 1;
        try expect(try guest.replyWith(start, input, &fuel));
        try equal(0, fuel);
        try fails(error.NotWaiting, guest.reply(start, false, &fuel));
        const deep = try request(guest, 1, prefix != input);
        fuel = 1;
        try fails(error.WrongRequest, guest.replyWith(start, false, &fuel));
        try expect(try guest.reply(deep, response, &fuel));
        try finish(guest, !response);

        const original = try Dialog.start(alloc, program, prefix, &names, .{});
        defer original.deinit();
        const trial = try original.capture(try request(original, 0, prefix));
        try fails(error.NoSuccessor, trial.forkWith(alloc, input, 1, .{}));
        for ([_]?usize{ null, 0 }) |offer| {
            const branch = try trial.forkWith(alloc, input, offer, .{});
            defer branch.deinit();
            const nested = try request(branch, if (offer == null) 1 else 2, prefix != input);
            const continuation = try branch.capture(nested);
            try fails(error.NoComputation, continuation.forkWith(alloc, false, null, .{}));
            for ([_]bool{ response, !response }) |reply| {
                const child = try continuation.fork(alloc, reply, .{});
                defer child.deinit();
                try finish(child, !reply);
            }
        }
        const direct = try trial.forkUnder(alloc, input, 0, .{});
        defer direct.deinit();
        try finish(direct, input);
    }
}

test "entry refusal preserves a direct reply and an independently reusable trial" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    for ([_]p.run.context.Capacity{ .{ .frames = 2 }, .{ .values = 13 } }) |limit| {
        const guest = try Dialog.start(alloc, program, false, &names, limit);
        defer guest.deinit();
        const start = try request(guest, 0, false);
        var fuel: usize = 1;
        try fails(error.NoSpace, guest.replyWith(start, true, &fuel));
        try equal(0, fuel);
        try equal(start, (try guest.pump(&fuel)).request);
        const trial = try guest.capture(start);
        const short = try trial.forkWith(alloc, true, null, limit);
        defer short.deinit();
        fuel = 64;
        try fails(error.NoSpace, short.pump(&fuel));
        const plain = try trial.fork(alloc, false, limit);
        defer plain.deinit();
        try finish(plain, false);
        const full = try trial.forkWith(alloc, true, null, .{});
        defer full.deinit();
        _ = try request(full, 1, true);
    }
}

test "even an unused computation must match the reply slot and effect row" {
    var program = source;
    var changed = blocks;
    var ops = body;
    program.blocks = &changed;
    changed[1].body = &ops;
    ops[1].request.computation = 2;
    try fails(error.InvalidSlot, Checked.admit(alloc, program, .{}));
    ops[1].request.computation = 0;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    ops[1] = body[1];
    changed[1].signature = 0;
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
}
