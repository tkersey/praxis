const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

fn program(comptime repeatable: bool) d.Program {
    return .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .fresh = 0 },
                .{ .close = .{ .block = 2, .capture = 1 } },
                .{ .close = .{ .block = 1 } },
                .{ .handle = .{ .body = 3, .argument = 0, .clause = 2 } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{ .{ .perform = 0 }, .{ .perform = 1 } }, .result = 2 },
            .{ .signature = 0, .capture = .cell, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = repeatable } },
                .{ .write = .{ 1, 2 } },
                .{ .read = 1 },
            }, .result = 4 },
        },
    };
}

const exact: p.run.context.Capacity = .{ .frames = 3, .values = 13, .closures = 2, .cells = 1 };
const names = [_]Dialog.Name{@splat(34)};

test "§6.3 neither a crossed request nor a one-shot request can be captured" {
    const checked = try p.check.context.CheckedProgram.admit(alloc, program(false), .{});
    defer checked.deinit();
    const guest = try Dialog.start(alloc, checked, false, &names, exact);
    defer guest.deinit();
    var fuel: usize = 32;
    const request = (try guest.pump(&fuel)).request;
    var changed = request;
    changed.payload = true;
    try fails(error.WrongRequest, guest.capture(changed));
    try fails(error.OneShot, guest.capture(request));
    try equal(request, (try guest.pump(&fuel)).request);
    try std.testing.expect(try guest.reply(request, true, &fuel));
    try equal(true, (try guest.pump(&fuel)).request.payload);
}

const copy_steps = 1 + 1 + 2 + 3 + 7 + 1;

fn exercise(a: std.mem.Allocator, trial: *const Dialog.Trial, old: Dialog.Request) !void {
    const guest = try trial.fork(a, true, exact);
    defer guest.deinit();
    var fuel: usize = copy_steps + 4;
    try equal(Dialog.Progress.paused, try guest.pump(&fuel));
    try equal(0, fuel);
    fuel = 1;
    const next = (try guest.pump(&fuel)).request;
    try equal(true, next.payload);
    try equal(old.name, next.name);
    try std.testing.expect(old.occurrence != next.occurrence);
    fuel = 6;
    try fails(error.WrongRequest, guest.reply(old, true, &fuel));
    try std.testing.expect(try guest.reply(next, false, &fuel));
    try equal(Dialog.Progress{ .returned = false }, try guest.pump(&fuel));
    try equal(0, fuel);
}

test "§6.2 copy only the initialized prefix and retain its installation on every retry" {
    const checked = try p.check.context.CheckedProgram.admit(alloc, program(true), .{});
    defer checked.deinit();
    const guest = try Dialog.start(alloc, checked, false, &names, exact);
    defer guest.deinit();
    var fuel: usize = 6;
    const request = (try guest.pump(&fuel)).request;
    try equal(0, fuel);
    const trial = try guest.capture(request);
    try fails(error.Captured, guest.capture(request));
    inline for (.{ "frames", "values", "closures", "cells" }) |field| {
        var less = exact;
        @field(less, field) -= 1;
        try fails(error.NoSpace, trial.fork(alloc, true, less));
    }
    for (0..copy_steps + 1) |cut| {
        const branch = try trial.fork(alloc, false, exact);
        defer branch.deinit();
        fuel = cut;
        try equal(Dialog.Progress.paused, try branch.pump(&fuel));
        try equal(0, fuel);
        try fails(error.NotWaiting, branch.reply(request, true, &fuel));
    }
    try std.testing.checkAllAllocationFailures(alloc, exercise, .{ trial, request });
    try exercise(alloc, trial, request);
}

test "§6.3 a paused branch survives a failed fork and a completed sibling" {
    var data: [8192]u8 = undefined;
    var space = std.heap.FixedBufferAllocator.init(&data);
    const a = space.allocator();
    _ = try a.alloc(u8, 3);
    const checked = try p.check.context.CheckedProgram.admit(a, program(true), .{});
    const guest = try Dialog.start(a, checked, false, &names, exact);
    var fuel: usize = 6;
    const request = (try guest.pump(&fuel)).request;
    const trial = try guest.capture(request);
    const frozen = space.end_index;
    for (0..copy_steps + 1) |cut| {
        try equal(frozen, space.end_index);
        const held = try trial.fork(a, false, exact);
        defer held.deinit();
        fuel = cut;
        try equal(Dialog.Progress.paused, try held.pump(&fuel));
        try equal(0, fuel);
        const mark = space.end_index;
        {
            const rest = try a.alloc(u8, data.len - mark);
            defer a.free(rest);
            try fails(error.OutOfMemory, trial.fork(a, true, exact));
        }
        try exercise(a, trial, request);
        try equal(mark, space.end_index);
        fuel = copy_steps + 5 - cut;
        const next = (try held.pump(&fuel)).request;
        try equal(false, next.payload);
        try equal(0, fuel);
    }
    try equal(frozen, space.end_index);
    guest.deinit();
    checked.deinit();
    try equal(3, space.end_index);
}
