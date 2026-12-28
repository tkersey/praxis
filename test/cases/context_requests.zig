const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

fn arm(target: usize) d.Block {
    return .{
        .signature = 0,
        .capture = .bit,
        .body = &.{},
        .result = 0,
        .branch = .{ .when = 0, .target = target },
    };
}

fn ask(comptime site: usize) d.Block {
    return .{
        .signature = 0,
        .capture = .bit,
        .body = &.{.{ .request = .{ .site = site, .payload = 1 } }},
        .result = 2,
    };
}

fn budget(guest: *Dialog, stepped: bool, steps: usize) !usize {
    if (!stepped) return steps + 3;
    var fuel: usize = 0;
    for (1..steps) |_| {
        try expect(try guest.pump(&fuel) == .paused);
        fuel = 1;
        try expect(try guest.pump(&fuel) == .paused);
        try equal(0, fuel);
    }
    return 1;
}

fn exchange(
    guest: *Dialog,
    stepped: bool,
    steps: usize,
    name: Dialog.Name,
    payload: bool,
    answer: bool,
) !Dialog.Request {
    var fuel = try budget(guest, stepped, steps);
    const request = switch (try guest.pump(&fuel)) {
        .request => |r| r,
        else => return error.ExpectedRequest,
    };
    try equal(if (stepped) @as(usize, 0) else 3, fuel);
    try equal(name, request.name);
    try equal(payload, request.payload);

    if (stepped) {
        try expect(!try guest.reply(request, answer, &fuel));
        fuel = 3;
        switch (try guest.pump(&fuel)) {
            .request => |again| try equal(request, again),
            else => return error.LostRequest,
        }
        try equal(3, fuel);
    }
    try expect(try guest.reply(request, answer, &fuel));
    try equal(2, fuel);
    return request;
}

test "§4.1 guest chooses a late-bound operation from the first reply and a captured bit" {
    const bits = [_]bool{ false, true };
    for (bits) |reverse| {
        const checked = try p.check.context.CheckedProgram.admit(alloc, .{
            .operations = 2,
            .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
            .blocks = &.{
                .{ .signature = 0, .body = &.{
                    .{ .negate = 0 },
                    .{ .close = .{ .block = 1, .capture = 0 } },
                    .{ .call = .{ 2, 1 } },
                    .{ .xor_bits = .{ 0, 3 } },
                }, .result = 4 },
                .{ .signature = 0, .capture = .bit, .body = &.{
                    .{ .request = .{ .site = 0, .payload = 0 } },
                    .{ .xor_bits = .{ 2, 1 } },
                    .{ .negate = 3 },
                    .{ .close = .{ .block = 2, .capture = 2 } },
                    .{ .call = .{ 5, if (reverse) 3 else 4 } },
                    .{ .close = .{ .block = 3, .capture = 2 } },
                    .{ .call = .{ 7, if (reverse) 4 else 3 } },
                    .{ .xor_bits = .{ 6, 8 } },
                    .{ .xor_bits = .{ 9, 2 } },
                }, .result = 10 },
                arm(4),
                arm(5),
                ask(0),
                ask(1),
            },
        }, .{});
        defer checked.deinit();

        for (bits) |swap| {
            var a: Dialog.Name = @splat(0x41);
            var b = a;
            b[b.len - 1] = 0x42;
            if (swap) std.mem.swap(Dialog.Name, &a, &b);
            for (0..8) |history| {
                const bit = history & 4 != 0;
                const first = history & 2 != 0;
                const second = history & 1 != 0;
                const use_b = (first != bit) != reverse;
                for (bits) |stepped| {
                    var names = [_]Dialog.Name{ a, b };
                    const guest = try Dialog.start(alloc, checked, bit, &names, .{});
                    defer guest.deinit();
                    names = .{ b, a };
                    const r = try exchange(guest, stepped, 4, a, !bit, first);
                    const s = try exchange(
                        guest,
                        stepped,
                        if (use_b) 9 else 6,
                        if (use_b) b else a,
                        first,
                        second,
                    );
                    try expect(r.occurrence != s.occurrence);

                    var fuel = try budget(guest, stepped, if (use_b) 6 else 9);
                    switch (try guest.pump(&fuel)) {
                        .returned => |answer| try equal((bit != first) != second, answer),
                        else => return error.ExpectedReturn,
                    }
                    try equal(if (stepped) @as(usize, 0) else 3, fuel);
                }
            }
        }
    }
}
