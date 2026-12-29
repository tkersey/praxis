const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const names = [_]Dialog.Name{
    @splat('P'),
    @splat('H'),
    @splat('K'),
    @splat('k'),
    @splat('h'),
    @splat('p'),
};

fn mark(comptime site: usize) d.Block {
    return .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = site, .payload = 0 } }},
        .result = 1,
    };
}

fn start(guest: *Dialog) !Dialog.Request {
    var fuel: usize = 64;
    const event = try guest.pump(&fuel);
    try expect(event == .request);
    const r = event.request;
    try equal(names[2], r.name);
    try equal(false, r.payload);
    return r;
}

fn trace(guest: *Dialog, expected: []const u8) !void {
    var bit = true;
    for (expected) |name| {
        var fuel: usize = 128;
        const event = try guest.pump(&fuel);
        try expect(event == .request);
        const r = event.request;
        try equal(@as(Dialog.Name, @splat(name)), r.name);
        try equal(bit, r.payload);
        bit = !bit;
        try std.testing.expect(try guest.reply(r, bit, &fuel));
    }
    var fuel: usize = 16;
    try equal(Dialog.Progress{ .returned = bit }, try guest.pump(&fuel));
}

fn shallowProgram() !*const p.check.context.CheckedProgram {
    return p.check.context.CheckedProgram.admit(alloc, .{
        .operations = names.len,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 6 } },
                .{ .close = .{ .block = 11 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 3 } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 7 } },
                .{ .close = .{ .block = 10 } },
                .{
                    .handle = .{
                        .body = 1,
                        .argument = 0,
                        .clause = 2,
                        .on_return = 3,
                        .allow_shallow = true,
                    },
                },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 3 } },
                .{ .call = .{ 1, 0 } },
                .{ .perform = 2 },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 4 } },
                .{ .close = .{ .block = 8 } },
                .{ .close = .{ .block = 9 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 3 } },
                .{ .perform = 4 },
            }, .result = 5 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 5 } },
                .{ .call = .{ 1, 0 } },
                .{ .perform = 2 },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            mark(0),
            mark(1),
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 5 } },
                .{ .request = .{ .site = 2, .payload = 0, .repeatable = true, .computation = 1 } },
                .{ .perform = 2 },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .request = .{ .site = 3, .payload = 0 } },
                .{ .perform = 1 },
            }, .result = 2 },
            mark(4),
            mark(5),
        },
    }, .{});
}

test "§6.3 shallow resume removes H across intervening K frames and keeps K and P" {
    const program = try shallowProgram();
    defer program.deinit();
    const original = try Dialog.start(alloc, program, false, &names, .{});
    defer original.deinit();
    const trial = try original.capture(try start(original));
    const shallow = try trial.forkShallow(alloc, .{ .value = true }, .{});
    defer shallow.deinit();
    try trace(shallow, "PKPkPPPp");
    const deep = try trial.fork(alloc, true, .{});
    defer deep.deinit();
    try trace(deep, "HKHkHHHhp");

    const direct = try Dialog.start(alloc, program, false, &names, .{});
    defer direct.deinit();
    var fuel: usize = 1;
    try std.testing.expect(try direct.replyShallow(try start(direct), .{ .compute = true }, &fuel));
    fuel = 7;
    try equal(Dialog.Progress.paused, try direct.pump(&fuel));
    try equal(0, fuel);
    fuel = 1;
    try expect(try direct.pump(&fuel) == .request);
    try trace(direct, "PPKPkPPPp"); // even the injected computation observes P
}

const pure = [_]d.Signature{
    .{ .input = .bit, .output = .bit, .requests = true },
    .{ .input = .bit, .output = .bit },
    .{ .input = .bit, .output = .bit, .performs = true },
    .{ .input = .bit, .output = .cell },
};

const install = [_]d.Op{
    .{ .close = .{ .block = 1 } },
    .{ .close = .{ .block = 2 } },
    .{
        .handle = .{ .body = 1, .argument = 0, .clause = 2, .on_return = 2, .allow_shallow = true },
    },
};

const sample = [_]d.Block{
    .{ .signature = 0, .body = &install, .result = 3 },
    .{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 2 } },
        .{ .request = .{ .site = 0, .payload = 0, .repeatable = true, .computation = 1 } },
    }, .result = 2 },
    .{ .signature = 1, .body = &.{.{ .negate = 0 }}, .result = 1 },
};

fn next(guest: *Dialog) !Dialog.Request {
    var fuel: usize = 16;
    const event = try guest.pump(&fuel);
    try std.testing.expect(event == .request);
    return event.request;
}

fn done(guest: *Dialog, expected: bool) !void {
    var fuel: usize = 32;
    try equal(Dialog.Progress{ .returned = expected }, try guest.pump(&fuel));
}

const Checked = p.check.context.CheckedProgram;
const example = d.Program{ .operations = 1, .signatures = &pure, .blocks = &sample };
const expect = std.testing.expect;
const fails = std.testing.expectError;

test "direct and repeated shallow replies bypass the return clause" {
    const program = try Checked.admit(alloc, example, .{});
    defer program.deinit();
    const held = try Dialog.start(alloc, program, false, names[0..1], .{});
    defer held.deinit();
    const trial = try held.capture(try next(held));
    for ([_]bool{ false, true }) |compute| {
        const reply: Dialog.Reply = if (compute) .{ .compute = false } else .{ .value = false };
        const linear = try Dialog.start(alloc, program, false, names[0..1], .{});
        defer linear.deinit();
        const request = try next(linear);
        var fuel: usize = 0;
        try expect(!try linear.replyShallow(request, reply, &fuel));
        fuel = 1;
        try expect(try linear.replyShallow(request, reply, &fuel));
        try fails(error.NotWaiting, linear.reply(request, true, &fuel));
        try done(linear, compute);
        for (0..2) |_| {
            const bare = try trial.forkShallow(alloc, reply, .{});
            defer bare.deinit();
            try done(bare, compute);
            const deep = if (compute)
                try trial.forkWith(alloc, false, null, .{})
            else
                try trial.fork(alloc, false, .{});
            defer deep.deinit();
            try done(deep, !compute);
        }
    }
    const small = try Dialog.start(alloc, program, false, names[0..1], .{ .frames = 2 });
    defer small.deinit();
    const request = try next(small);
    var fuel: usize = 2;
    try fails(error.NoSpace, small.replyShallow(request, .{ .compute = true }, &fuel));
    try expect(try small.replyShallow(request, .{ .value = true }, &fuel));
    try done(small, true);
}

test "shallow choices need an outside recipient and a usable raw result" {
    var blocks = sample ++ [_]d.Block{.{
        .signature = 3,
        .body = &.{.{ .fresh = 0 }},
        .result = 1,
    }};
    var program = example;
    program.blocks = &blocks;

    var ops = [_]d.Op{ install[0], install[1], .{ .close = .{ .block = 3 } }, install[2] };
    blocks[0].body = &ops;
    blocks[0].result = 0;
    ops[3].handle.on_return = 3;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    ops[3].handle.allow_shallow = false;
    (try Checked.admit(alloc, program, .{})).deinit();

    var code = install;
    blocks[0] = sample[0];
    blocks[0].body = &code;
    blocks[1] = .{ .signature = 2, .body = &.{.{ .perform = 0 }}, .result = 1 };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    code[2].handle.allow_shallow = false;
    (try Checked.admit(alloc, program, .{})).deinit();

    blocks[1] = sample[1];
    const fixed = try Checked.admit(alloc, program, .{});
    defer fixed.deinit();
    const guest = try Dialog.start(alloc, fixed, false, names[0..1], .{});
    defer guest.deinit();
    const r = try next(guest);
    var fuel: usize = 1;
    try fails(error.NoShallow, guest.replyShallow(r, .{ .value = true }, &fuel));
    try equal(1, fuel);
    const trial = try guest.capture(r);
    try fails(error.NoShallow, trial.forkShallow(alloc, .{ .value = true }, .{}));
    const kept = try trial.fork(alloc, true, .{});
    defer kept.deinit();
    try done(kept, false);
}
