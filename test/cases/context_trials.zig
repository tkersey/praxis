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

const contract: p.check.context.CheckedProgram.Contract = .{
    .promise = "private trials",
    .rules = "literal",
    .observations = "copy work and capacity",
    .dependencies = "",
};

test "E1 a dead cell costs no space or copy steps before or after restore" {
    const program = try p.check.context.CheckedProgram.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{
                .signature = 0,
                .body = &.{.{ .fresh = 0 }},
                .result = 0,
                .branch = .{ .when = 0, .target = 1 },
            },
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .fresh = 1 },
                .{ .read = 2 },
            }, .result = 3 },
        },
    }, .{}, contract, 4096);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, true, names[0..1], .{});
    defer guest.deinit();
    const warm = try guest.capture((try advance(guest, 1)).request);
    const cut = try warm.checkpoint(alloc, 4096);
    defer cut.deinit();
    const cold = try Dialog.Trial.restore(alloc, program, cut.bytes, cut.point, .{});
    defer cold.deinit();

    for ([_]usize{ 1, 0, 2 }) |cells| {
        for ([_]*const Dialog.Trial{ cold.trial(), warm }) |trial| {
            const branch = try trial.fork(alloc, true, .{
                .frames = 1,
                .values = 4,
                .closures = 0,
                .cells = cells,
            });
            defer branch.deinit();
            var fuel: usize = 4;
            try equal(Dialog.Progress.paused, try branch.pump(&fuel));
            try equal(0, fuel);
            fuel = 3;
            if (cells == 0) {
                try fails(error.NoSpace, branch.pump(&fuel));
                try equal(2, fuel);
            } else {
                try equal(Dialog.Progress{ .returned = true }, try branch.pump(&fuel));
                try equal(0, fuel);
            }
        }
    }
}

fn cycle() !*const p.check.context.CheckedProgram {
    return p.check.context.CheckedProgram.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .{ .function = 1 } },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 1, .capture = 1 } },
                .{ .call = .{ 2, 0 } },
                .{ .close = .{ .block = 2 } },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .copy = 3 },
                .{ .call = .{ 3, 6 } },
                .{ .call = .{ 7, 6 } },
                .{ .xor_bits = .{ 8, 9 } },
            }, .result = 10 },
            .{ .signature = 2, .capture = .{ .function = 1 }, .body = &.{
                .{ .fresh = 0 },
                .{ .fresh = 1 },
                .{ .close = .{ .block = 3, .capture = 3 } },
                .{ .write = .{ 3, 4 } },
                .{ .close = .{ .block = 4, .capture = 3 } },
                .{ .close = .{ .block = 2 } },
            }, .result = 6 },
            .{ .signature = 1, .body = &.{}, .result = 0 },
            .{ .signature = 1, .capture = .{ .binding = 1 }, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .write = .{ 1, 2 } },
                .{ .negate = 0 },
            }, .result = 4 },
            .{ .signature = 1, .capture = .{ .binding = 1 }, .body = &.{
                .{ .read = 1 },
                .{ .call = .{ 2, 0 } },
            }, .result = 3 },
        },
    }, .{}, contract, 4096);
}

fn stepCapture(guest: *Dialog, stop: Dialog.Request) !*const Dialog.Trial {
    var fuel: usize = 0;
    try equal(null, try guest.captureStep(stop, &fuel));
    try equal(stop, (try guest.pump(&fuel)).request);
    var wrong = stop;
    wrong.payload = !stop.payload;
    for (0..64) |_| {
        fuel = 1;
        const maybe = try guest.captureStep(stop, &fuel);
        try equal(0, fuel);
        if (maybe) |trial| return trial;
        fuel = 1;
        try fails(error.WrongRequest, guest.captureStep(wrong, &fuel));
        try fails(error.Captured, guest.reply(stop, true, &fuel));
        try fails(error.Captured, guest.pump(&fuel));
        try equal(1, fuel);
    }
    return error.CaptureStalled;
}

test "E1 a paused capture relocates cyclic aliases before every branch" {
    const program = try cycle();
    defer program.deinit();
    var once = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const guest = try Dialog.start(once.allocator(), program, false, names[0..1], .{});
    defer guest.deinit();
    const warm = try stepCapture(guest, try request(guest, 0, 1));
    try expect(!once.has_induced_failure);
    const cut = try warm.checkpoint(alloc, 4096);
    defer cut.deinit();
    const cold = try Dialog.Trial.restore(alloc, program, cut.bytes, cut.point, .{});
    defer cold.deinit();

    var remaining: ?usize = null;
    for ([_]*const Dialog.Trial{ cold.trial(), warm }) |trial| {
        try fails(error.NoSpace, trial.fork(alloc, false, .{ .cells = 0 }));
        try fails(error.NoSpace, trial.fork(alloc, false, .{ .closures = 4 }));
        const inner = try trial.fork(alloc, true, .{ .cells = 1, .closures = 5 });
        defer inner.deinit();
        var fuel: usize = 64;
        const stop = try request(inner, 0, 1);
        const nested = try inner.captureStep(stop, &fuel) orelse return error.CaptureStalled;
        if (remaining) |prior| try equal(prior, fuel) else remaining = fuel;
        for ([_]bool{ true, false }) |answer| {
            const branch = try nested.fork(alloc, answer, .{ .cells = 1, .closures = 6 });
            defer branch.deinit();
            try equal(Dialog.Progress{ .returned = true }, try advance(branch, 1));
        }
        const copy = try trial.checkpoint(alloc, cut.bytes.len);
        defer copy.deinit();
        try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);
    }
}
