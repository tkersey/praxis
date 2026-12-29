const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const names = [_]Dialog.Name{ @splat('P'), @splat('N'), @splat('T'), @splat('W'), @splat('O') };
const exact: p.run.context.Capacity = .{ .frames = 1, .values = 8, .cells = 1, .closures = 0 };

const call = d.Op{ .request = .{ .site = 0, .payload = 0, .nested = 1 } };
const closed = d.Program{
    .operations = 1,
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = .bit, .output = .bit },
        .{ .input = .bit, .output = .bit, .performs = true },
        .{ .input = .bit, .output = .byte },
    },
    .blocks = &.{
        .{ .signature = 0, .body = &.{call}, .result = 1 },
        .{ .signature = 1, .body = &.{.{ .negate = 0 }}, .result = 1 },
    },
};

test "a nested trial has a closed entry and a single reply source" {
    var input = closed;
    var blocks = closed.blocks[0..2].*;
    var code = [_]d.Op{call};
    input.blocks = &blocks;
    blocks[0].body = &code;
    code[0].request.nested = 2;
    try fails(error.InvalidTarget, Checked.admit(alloc, input, .{}));
    code[0] = call;
    code[0].request.repeatable = true;
    try fails(error.InvalidNested, Checked.admit(alloc, input, .{}));
    code[0] = call;
    code[0].request.computation = 0;
    try fails(error.InvalidNested, Checked.admit(alloc, input, .{}));
    code[0] = call;
    blocks[1].capture = .cell;
    try fails(error.InvalidCapture, Checked.admit(alloc, input, .{}));
    blocks[1].capture = null;
    blocks[1].signature = 2;
    try fails(error.UndeclaredEffect, Checked.admit(alloc, input, .{}));
    blocks[1] = .{ .signature = 3, .body = &.{.{ .byte = 7 }}, .result = 1 };
    try fails(error.WrongSort, Checked.admit(alloc, input, .{}));
}

fn nestedAllocation(a: std.mem.Allocator) !void {
    const program = try Checked.admit(alloc, closed, .{});
    defer program.deinit();
    const parent = try Dialog.startLinear(alloc, program, false, names[0..1], exact);
    defer parent.deinit();
    var fuel: usize = 1;
    const pending = (try parent.pump(&fuel)).request;
    const child = parent.beginNested(pending, a, exact) catch |err| {
        try equal(pending, (try parent.pump(&fuel)).request);
        const retry = try parent.beginNested(pending, alloc, exact);
        retry.deinit();
        return err;
    };
    defer child.deinit();
    fuel = 2;
    try equal(Dialog.Progress{ .returned = true }, try child.pump(&fuel));
    try fails(error.Finished, child.pump(&fuel));
    fuel = 2;
    try expect(try parent.join(pending, child, &fuel));
    try equal(Dialog.Progress{ .returned = true }, try parent.pump(&fuel));
}

test "failed child allocation leaves the pending parent available" {
    try std.testing.checkAllAllocationFailures(alloc, nestedAllocation, .{});
}

const BeginOnAllocation = struct {
    parent: *Dialog,
    pending: Dialog.Request,
    fail: bool,
    result: ?anyerror = null,

    fn allocator(self: *BeginOnAllocation) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = acquire,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn acquire(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *BeginOnAllocation = @ptrCast(@alignCast(ctx));
        if (self.parent.beginNested(self.pending, alloc, exact)) |extra| {
            extra.deinit();
            self.result = error.UnexpectedSuccess;
        } else |err| self.result = err;
        if (self.fail) return null;
        return alloc.rawAlloc(len, alignment, ra);
    }

    fn release(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        alloc.rawFree(bytes, alignment, ra);
    }
};

test "a child allocation excludes a second start even when the allocation fails" {
    const program = try Checked.admit(alloc, closed, .{});
    defer program.deinit();
    for ([_]bool{ false, true }) |fail| {
        const parent = try Dialog.startLinear(alloc, program, false, names[0..1], exact);
        defer parent.deinit();
        var fuel: usize = 2;
        const pending = (try parent.pump(&fuel)).request;
        var hook = BeginOnAllocation{ .parent = parent, .pending = pending, .fail = fail };
        const start = parent.beginNested(pending, hook.allocator(), exact);
        const child = if (fail) retry: {
            try fails(error.OutOfMemory, start);
            try equal(pending, (try parent.pump(&fuel)).request);
            try equal(1, fuel);
            break :retry try parent.beginNested(pending, alloc, exact);
        } else try start;
        defer child.deinit();
        try equal(error.ChildPending, hook.result orelse return error.MissingCallback);
        try equal(pending, (try parent.pump(&fuel)).request);
        try fails(error.ChildPending, parent.reply(pending, false, &fuel));
        try equal(1, fuel);
        var steps: usize = 2;
        try equal(Dialog.Progress{ .returned = true }, try child.pump(&steps));
        try expect(try parent.join(pending, child, &fuel));
        try equal(0, fuel);
        fuel = 1;
        try equal(Dialog.Progress{ .returned = true }, try parent.pump(&fuel));
    }
}

fn request(guest: *Dialog, site: usize, payload: bool) !Dialog.Request {
    var fuel: usize = 64;
    const r = (try guest.pump(&fuel)).request;
    try equal(names[site], r.name);
    try equal(payload, r.payload);
    try equal(site == 1, r.nested);
    return r;
}

const Nested = struct { pending: Dialog.Request, child: *Dialog, trial: *const Dialog.Trial };

fn begin(parent: *Dialog) !Nested {
    var fuel: usize = 1;
    const prefix = try request(parent, 0, false);
    try fails(error.OneShot, parent.capture(prefix));
    try expect(try parent.reply(prefix, true, &fuel));
    const pending = try request(parent, 1, true);
    fuel = 1;
    try fails(error.NestedRequired, parent.reply(pending, false, &fuel));
    try equal(1, fuel);
    var short = exact;
    short.values -= 1;
    try fails(error.NoSpace, parent.beginNested(pending, alloc, short));
    try equal(pending, try request(parent, 1, true));
    const child = try parent.beginNested(pending, alloc, exact);
    errdefer child.deinit();
    try fails(error.ChildPending, parent.beginNested(pending, alloc, exact));
    const trial = try child.capture(try request(child, 2, true));
    return .{ .pending = pending, .child = child, .trial = trial };
}

fn finish(guest: *Dialog, marker: Dialog.Request, result: bool) !void {
    var fuel: usize = 4;
    try expect(try guest.reply(marker, !result, &fuel));
    try equal(Dialog.Progress{ .returned = result }, try guest.pump(&fuel));
}

fn select(parent: *Dialog, pending: Dialog.Request, winner: *Dialog, result: bool) !void {
    var fuel: usize = 0;
    try expect(!try parent.join(pending, winner, &fuel));
    fuel = 1;
    try expect(try parent.join(pending, winner, &fuel));
    try equal(0, fuel);
    try fails(error.NotWaiting, parent.join(pending, winner, &fuel));
    const outside = try request(parent, 4, result);
    try fails(error.OneShot, parent.capture(outside));
    try finish(parent, outside, result);
}

test "E1 a linear parent selects its own completed child once while a sibling is copying" {
    const program = try p.check.context.CheckedProgram.admit(alloc, .{
        .operations = names.len,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .fresh = 0 },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .request = .{ .site = 1, .payload = 2, .nested = 1 } },
                .{ .read = 1 },
                .{ .xor_bits = .{ 3, 4 } },
                .{ .request = .{ .site = 4, .payload = 5, .repeatable = true } },
            }, .result = 5 },
            .{ .signature = 0, .body = &.{
                .{ .fresh = 0 },
                .{ .request = .{ .site = 2, .payload = 0, .repeatable = true } },
                .{ .read = 1 },
                .{ .xor_bits = .{ 2, 3 } },
                .{ .write = .{ 1, 4 } },
                .{ .request = .{ .site = 3, .payload = 4 } },
                .{ .read = 1 },
            }, .result = 7 },
        },
    }, .{});
    defer program.deinit();
    const first = try Dialog.startLinear(alloc, program, false, &names, exact);
    defer first.deinit();
    const second = try Dialog.startLinear(alloc, program, false, &names, exact);
    defer second.deinit();
    const a = try begin(first);
    defer a.child.deinit();
    const b = try begin(second);
    defer b.child.deinit();

    const late = try a.trial.fork(alloc, false, exact);
    defer late.deinit();
    var fuel: usize = 1;
    try equal(Dialog.Progress.paused, try late.pump(&fuel));
    fuel = 1;
    try fails(error.UnfinishedChild, first.join(a.pending, late, &fuel));
    const winner = try a.trial.fork(alloc, true, exact);
    defer winner.deinit();
    const written = try request(winner, 3, false);
    const sibling = try a.trial.fork(alloc, false, exact);
    defer sibling.deinit();
    try finish(sibling, try request(sibling, 3, true), true);
    try finish(winner, written, false);
    try fails(error.WrongChild, second.join(b.pending, winner, &fuel));
    try equal(1, fuel);
    try select(first, a.pending, winner, false);
    try finish(late, try request(late, 3, true), true);
    const other = try b.trial.fork(alloc, false, exact);
    defer other.deinit();
    try finish(other, try request(other, 3, true), true);
    try select(second, b.pending, other, true);
}
