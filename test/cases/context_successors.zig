const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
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

fn example() !*const p.check.context.CheckedProgram {
    return p.check.context.CheckedProgram.admit(alloc, .{
        .operations = names.len,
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
            clause(4),
            clause(2),
            clause(3),
            .{
                .signature = 0,
                .body = &.{.{ .request = .{ .site = 5, .payload = 0 } }},
                .result = 1,
            },
        },
    }, .{});
}

test "E1 change only the receiving clause across a captured call and its caller" {
    const program = try example();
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
