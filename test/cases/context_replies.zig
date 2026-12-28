const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const Checked = p.check.context.CheckedProgram;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const pure: d.Signature = .{ .input = .bit, .output = .bit };
const effect: d.Signature = .{ .input = .bit, .output = .bit, .requests = true };
const names = [_]Dialog.Name{@splat(0x62)};
const body = [_]d.Op{
    .{ .request = .{ .site = 0, .payload = 0 } },
    .{ .request = .{ .site = 0, .payload = 0 } },
    .{ .xor_bits = .{ 1, 2 } },
};
const source: d.Program = .{
    .operations = 1,
    .signatures = &.{effect},
    .blocks = &.{.{ .signature = 0, .body = &body, .result = 3 }},
};

test "§6.1 requests require declared effects on every call and transfer" {
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .imports = 0 }));
    var program = source;
    program.operations = 0;
    try fails(error.InvalidSite, Checked.admit(alloc, program, .{}));
    program = source;
    program.signatures = &.{pure};
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    program.signatures = &.{ pure, effect };
    const target: d.Block = .{ .signature = 1, .body = &body, .result = 3 };
    const call: d.Block = .{
        .signature = 0,
        .body = &.{ .{ .close = .{ .block = 1 } }, .{ .call = .{ 1, 0 } } },
        .result = 2,
    };
    program.blocks = &.{ call, target };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    program.blocks = &.{
        .{ .signature = 0, .body = &.{}, .result = 0, .branch = .{ .when = 0, .target = 1 } },
        target,
    };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    program.blocks = &.{.{ .signature = 1, .body = &.{
        .{ .fresh = 0 }, .{ .request = .{ .site = 0, .payload = 1 } },
    }, .result = 2 }};
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
}

fn blocked(guest: *Dialog) !Dialog.Request {
    var fuel: usize = 10;
    const r = try guest.pump(&fuel);
    try equal(9, fuel);
    return r.request;
}

fn refuse(guest: *Dialog, wrong: Dialog.Request, current: Dialog.Request) !void {
    var fuel: usize = 20;
    try fails(error.WrongRequest, guest.reply(wrong, false, &fuel));
    try equal(current, (try guest.pump(&fuel)).request);
    try equal(20, fuel);
}

test "§6.2 foreign, changed and stale replies preserve the matching option at both stops" {
    const program = try Checked.admit(alloc, source, .{ .imports = 1 });
    defer program.deinit();
    try fails(error.WrongBindings, p.run.context.Guest.start(alloc, program, true, .{}));
    try fails(error.WrongBindings, Dialog.start(alloc, program, true, &.{}, .{}));
    try fails(error.WrongBindings, Dialog.start(alloc, program, true, &.{
        names[0],
        names[0],
    }, .{}));
    const old = blk: {
        const first = try Dialog.start(alloc, program, true, &names, .{});
        defer first.deinit();
        break :blk try blocked(first);
    };
    for (0..4) |answers| {
        const guest = try Dialog.start(alloc, program, true, &names, .{});
        defer guest.deinit();
        const peer = try Dialog.start(alloc, program, true, &names, .{});
        defer peer.deinit();
        const foreign = try blocked(peer);
        var stale = old;
        for ([_]usize{ 1, 2 }) |mask| {
            var fuel: usize = 0;
            try fails(error.NotWaiting, guest.reply(stale, true, &fuel));
            try expect(try guest.pump(&fuel) == .paused);
            const current = try blocked(guest);
            try equal(stale.name, current.name);
            try equal(stale.payload, current.payload);
            try refuse(guest, stale, current);
            try refuse(guest, foreign, current);
            var changed = current;
            changed.payload = false;
            try refuse(guest, changed, current);
            changed = current;
            changed.name[15] ^= 1;
            try refuse(guest, changed, current);
            const reply = answers & mask != 0;
            try expect(!try guest.reply(current, !reply, &fuel));
            fuel = 1;
            try expect(try guest.reply(current, reply, &fuel));
            try equal(0, fuel);
            try fails(error.NotWaiting, guest.reply(current, reply, &fuel));
            stale = current;
        }
        var fuel: usize = 4;
        try equal(answers == 1 or answers == 2, (try guest.pump(&fuel)).returned);
        try fails(error.NotWaiting, guest.reply(stale, true, &fuel));
        try fails(error.Finished, guest.pump(&fuel));
        try equal(2, fuel);
        try equal(foreign, (try peer.pump(&fuel)).request);
        try equal(2, fuel);
    }
}

fn abandon(a: std.mem.Allocator, program: *const Checked) !void {
    const guest = try Dialog.start(a, program, true, &names, .{});
    defer guest.deinit();
    _ = try blocked(guest);
}

test "§6.2 allocation failure and abandonment leave the immutable program usable" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    try std.testing.checkAllAllocationFailures(alloc, abandon, .{program});
    try abandon(alloc, program);
}

test "§5 discard and recreate a paused dialog in the same fixed storage" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    var data: [8192]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&data);
    var prior: ?Dialog.Request = null;
    for (0..32) |_| {
        {
            const guest = try Dialog.start(space.allocator(), program, false, &names, .{
                .frames = 1,
                .values = 4,
                .closures = 0,
                .cells = 1,
            });
            defer guest.deinit();
            const request = try blocked(guest);
            if (prior) |old| try refuse(guest, old, request);
            prior = request;
        }
        try equal(0, space.end_index);
    }
}
