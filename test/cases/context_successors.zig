const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const names = [_]Dialog.Name{
    @splat('s'),
    @splat('y'),
    @splat('X'),
    @splat('Y'),
    @splat('D'),
    @splat('O'),
};

fn clause(comptime site: usize) d.Block {
    return .{
        .signature = 1,
        .body = &.{
            .{ .request = .{ .site = site, .payload = 0, .repeatable = true } },
            .{ .perform = 1 }, // the outer installation sees the private reply
        },
        .result = 2,
    };
}

fn advance(guest: *Dialog) !Dialog.Progress {
    for (0..128) |_| {
        var fuel: usize = 1;
        const event = try guest.pump(&fuel);
        try equal(0, fuel);
        if (event != .paused) return event;
    }
    return error.MissingBoundary;
}

fn answer(guest: *Dialog, site: usize, payload: bool, bit: bool) !void {
    const pending = (try advance(guest)).request;
    try equal(names[site], pending.name);
    try equal(payload, pending.payload);
    var fuel: usize = 1;
    try std.testing.expect(try guest.reply(pending, bit, &fuel));
}

fn dispatch(guest: *Dialog, site: usize, payload: bool, state: bool) !void {
    try answer(guest, site, payload, state);
    try answer(guest, 5, state, !state);
}

fn run(trial: *const Dialog.Trial, successor: ?usize, state: bool) !void {
    const guest = if (successor) |i|
        try trial.forkUnder(alloc, true, i, .{})
    else
        try trial.fork(alloc, true, .{});
    defer guest.deinit();
    const site = if (successor) |i| 2 + i else 4;
    try answer(guest, 1, true, false); // yield after the identical go reply
    try dispatch(guest, site, true, state);
    try dispatch(guest, site, !state, !state);
    try dispatch(guest, 4, state, true); // call the original closure outside handle
    try equal(Dialog.Progress{ .returned = false }, try advance(guest));
}

fn example(receiver: d.Block, offer_outer: bool) !*const Checked {
    return nested(receiver, offer_outer, false);
}

fn nested(receiver: d.Block, offer_outer: bool, removable: bool) !*const Checked {
    return Checked.admit(alloc, .{
        .operations = names.len,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 7 } },
                .{ .close = .{ .block = 8 } },
                .{ .handle = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successors = if (offer_outer) .{ .first = 3, .count = 1 } else null,
                } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 4 } },
                .{ .close = .{ .block = 5 } },
                .{ .close = .{ .block = 6 } },
                .{
                    .handle = .{
                        .body = 1,
                        .argument = 0,
                        .clause = 2,
                        .successors = .{ .first = 3, .count = 2 },
                        .allow_shallow = removable,
                    },
                },
                .{ .call = .{ 2, 5 } },
            }, .result = 6 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 3 } },
                .{ .call = .{ 1, 0 } },
                .{ .perform = 2 },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .request = .{ .site = 1, .payload = 1 } },
                .{ .perform = 1 },
            }, .result = 3 },
            receiver,
            clause(2),
            clause(3),
            .{
                .signature = 0,
                .body = &.{.{ .request = .{ .site = 5, .payload = 0 } }},
                .result = 1,
            },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{});
}

test "E1 change only the receiving clause across a captured call and its caller" {
    const program = try example(clause(4), false);
    defer program.deinit();
    const original = try Dialog.start(alloc, program, false, &names, .{});
    defer original.deinit();
    const start = (try advance(original)).request;
    try equal(names[0], start.name);
    try equal(false, start.payload);
    const trial = try original.capture(start);
    try std.testing.expectError(error.NoSuccessor, trial.forkUnder(alloc, true, 2, .{}));
    try std.testing.expectError(
        error.NoSuccessor,
        trial.forkUnder(alloc, true, std.math.maxInt(usize), .{}),
    );
    try std.testing.expectError(error.NoSpace, trial.forkUnder(alloc, true, 1, .{ .frames = 0 }));
    for (0..8) |bits| {
        const first = bits & 1;
        try run(trial, first, bits & 2 != 0);
        try run(trial, 1 - first, bits & 4 != 0);
    }
    try run(trial, null, false);

    const x = try trial.forkUnder(alloc, true, 0, .{});
    defer x.deinit();
    try answer(x, 1, true, false);
    const selected = (try advance(x)).request;
    try equal(names[2], selected.name);
    const inside = try x.capture(selected);
    try std.testing.expectError(error.NoSuccessor, inside.forkUnder(alloc, true, 1, .{}));
    const again = try inside.fork(alloc, true, .{});
    defer again.deinit();
    try answer(again, 5, true, false);
    try dispatch(again, 2, false, false);
    try dispatch(again, 4, true, true);
    try equal(Dialog.Progress{ .returned = false }, try advance(again));
}

test "only a perform lets the receiving clause select the performer's successor" {
    var code = [_]d.Op{
        .{ .close = .{ .block = 8 } },
        .{ .request = .{
            .site = 4,
            .payload = 0,
            .computation = 1,
            .successor_target = .performer,
        } },
        .{ .perform = 2 },
    };
    const receiver = d.Block{ .signature = 1, .body = &code, .result = 3 };
    try std.testing.expectError(error.OneShot, example(receiver, true));
    code[1].request.repeatable = true;
    const program = try example(receiver, true);
    defer program.deinit();
    const original = try Dialog.start(alloc, program, false, &names, .{});
    defer original.deinit();
    try answer(original, 0, false, true);
    try answer(original, 1, true, false);
    const performed = (try advance(original)).request;
    try equal(names[4], performed.name);
    try equal(true, performed.payload);
    const trial = try original.capture(performed);
    for ([_]usize{ 2, 3, 4 }) |site| {
        const branch = switch (site) {
            2 => try trial.forkUnder(alloc, true, 0, .{}),
            3 => try trial.forkWith(alloc, true, 1, .{}),
            else => try trial.fork(alloc, true, .{}),
        };
        defer branch.deinit();
        try answer(branch, 5, true, false);
        try dispatch(branch, site, false, false);
        const called = (try advance(branch)).request;
        try equal(names[4], called.name);
        try equal(performed.payload, called.payload);
        const direct = try branch.capture(called);
        try std.testing.expectError(error.NoSuccessor, direct.forkUnder(alloc, true, 0, .{}));
        try std.testing.expectError(error.NoSuccessor, direct.forkWith(alloc, true, 0, .{}));
        const kept = try direct.fork(alloc, true, .{});
        defer kept.deinit();
        try answer(kept, 5, true, false);
        try equal(Dialog.Progress{ .returned = false }, try advance(kept));
    }

    code[1].request.successor_target = .ambient;
    const control = try example(receiver, true);
    defer control.deinit();
    const guest = try Dialog.start(alloc, control, false, &names, .{});
    defer guest.deinit();
    try answer(guest, 0, false, true);
    try answer(guest, 1, true, false);
    try dispatch(guest, 4, true, true);
    try dispatch(guest, 4, false, false);
    const called = (try advance(guest)).request;
    try equal(names[4], called.name);
    try equal(performed.payload, called.payload);
    const direct = try guest.capture(called);
    const changed = try direct.forkUnder(alloc, true, 0, .{});
    defer changed.deinit();
    try equal(Dialog.Progress{ .returned = true }, try advance(changed));
}

fn afterRemoval(guest: *Dialog) !void {
    try answer(guest, 5, true, false);
    const next = (try advance(guest)).request;
    try equal(names[4], next.name);
    const retained = try guest.capture(next);
    try std.testing.expectError(error.NoSuccessor, retained.forkUnder(alloc, true, 0, .{}));
    const plain = try retained.fork(alloc, true, .{});
    defer plain.deinit();
    try answer(plain, 5, true, false);
    try answer(plain, 5, false, false);
    try equal(names[4], (try advance(plain)).request.name);
}

test "the injected computation and body share the selected performer until shallow removal" {
    const program = try nested(.{ .signature = 1, .body = &.{
        .{ .close = .{ .block = 5 } },
        .{ .request = .{
            .site = 4,
            .payload = 0,
            .computation = 1,
            .successor_target = .performer,
            .repeatable = true,
        } },
        .{ .request = .{
            .site = 4,
            .payload = 2,
            .successor_target = .performer,
            .repeatable = true,
        } },
        .{ .perform = 3 },
    }, .result = 4 }, true, true);
    defer program.deinit();
    const original = try Dialog.start(alloc, program, false, &names, .{});
    defer original.deinit();
    try answer(original, 0, false, true);
    try answer(original, 1, true, false);
    const trial = try original.capture((try advance(original)).request);
    for ([_]bool{ true, false }) |direct| {
        const branch = try trial.forkWith(alloc, true, 1, .{});
        defer branch.deinit();
        const next = (try advance(branch)).request;
        try equal(names[2], next.name);
        if (direct) {
            var fuel: usize = 1;
            try equal(true, try branch.replyShallow(next, .{ .value = true }, &fuel));
            try afterRemoval(branch);
        } else {
            const inside = try branch.capture(next);
            const copy = try inside.forkShallow(alloc, .{ .value = true }, .{});
            defer copy.deinit();
            try afterRemoval(copy);
        }
    }
    const deep = try trial.forkReply(alloc, .{ .compute = true }, 1, .{});
    defer deep.deinit();
    try answer(deep, 2, true, false);
    var fuel: usize = 32;
    const first = (try deep.pumpObserved(&fuel)).performed;
    try equal(6, first.block);
    try dispatch(deep, 3, false, false);
    try answer(deep, 4, true, true);
    const outer = (try deep.pumpObserved(&fuel)).performed;
    try equal(7, outer.block);
    try std.testing.expect(first.attachment != outer.attachment);
    try answer(deep, 5, true, false);
    try equal(first, (try deep.pumpObserved(&fuel)).performed);
    try dispatch(deep, 3, false, false);
    try equal(names[4], (try advance(deep)).request.name);
}
