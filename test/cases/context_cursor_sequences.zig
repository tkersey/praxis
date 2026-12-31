const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Program = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const Cursor = p.run.context.Cursor;
const Event = std.meta.Tag(Dialog.Event);
const alloc = std.testing.allocator;
const deny = std.testing.failing_allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;
const names = [_]Dialog.Name{ @splat('A'), @splat('B') };
const capacity = p.run.context.Capacity{
    .frames = 3,
    .values = 16,
    .cells = 1,
    .closures = 2,
    .records = 1,
};

fn issue(edge: Event, flips: u2) !*const Program {
    var ops: [10]d.Op = undefined;
    ops[0..4].* = .{
        .{ .fresh = 0 },
        .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
        .{ .write = .{ 1, 2 } },
        .{ .read = 1 },
    };
    const x = 4 + @as(usize, flips);
    for (4..x) |i| ops[i] = .{ .negate = i };
    const result = switch (edge) {
        .returned => x,
        .request => blk: {
            ops[x] = .{ .request = .{ .site = 1, .payload = x } };
            ops[x + 1] = .{ .xor_bits = .{ x, x + 1 } };
            break :blk x + 2;
        },
        .observed => blk: {
            ops[x] = .{ .pair = .{ .product = 0, .left = 0, .right = x } };
            ops[x + 1] = .{ .observe = x + 1 };
            ops[x + 2] = .{ .negate = x };
            break :blk x + 3;
        },
        .performed => blk: {
            ops[x] = .{ .close = .{ .block = 1 } };
            ops[x + 1] = .{ .close = .{ .block = 2, .capture = 0 } };
            ops[x + 2] = .{ .handle = .{ .body = x + 1, .argument = x, .clause = x + 2 } };
            break :blk x + 3;
        },
        .paused => unreachable,
    };
    return Program.issueRuntime(alloc, .{
        .operations = 2,
        .products = &.{.{ .left = .bit, .right = .bit }},
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = ops[0..result], .result = result },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{
                .signature = 0,
                .capture = .bit,
                .body = &.{.{ .xor_bits = .{ 0, 1 } }},
                .result = 2,
            },
        },
    }, .{}, .{
        .promise = "one captured bit",
        .rules = "literal",
        .observations = "first event and terminal answer",
        .dependencies = "",
    }, 2048);
}

fn capture(program: *const Program, input: bool) !Dialog.Trial.Cut {
    const dialog = try Dialog.start(alloc, program, input, &names, capacity);
    defer dialog.deinit();
    var fuel: usize = 2;
    const first = (try dialog.pumpObserved(&fuel)).request;
    try equal(0, fuel);
    try equal(names[0], first.name);
    try equal(input, first.payload);
    return (try dialog.capture(first)).checkpoint(alloc, 2048);
}

const Prediction = struct {
    edge: Event,
    input: bool,
    bit: bool,
    ticks: usize,
    follow: bool,

    fn init(edge: Event, flips: u2, input: bool, reply: bool, follow: bool) Prediction {
        const copy_names_cell_slots_frame = names.len + 1 + 2 + 1;
        const reply_write_read = 3;
        const to_event: usize = switch (edge) {
            .request, .returned => 1,
            .observed => 2,
            .performed => 4,
            .paused => unreachable,
        };
        return .{
            .edge = edge,
            .input = input,
            .bit = reply != (flips & 1 != 0),
            .ticks = copy_names_cell_slots_frame + reply_write_read + to_event + flips,
            .follow = follow,
        };
    }

    fn finish(
        self: Prediction,
        cursor: *Cursor,
        own: Dialog.Event,
        other: Dialog.Event,
    ) !void {
        var fuel: usize = 8;
        try fails(error.Finished, cursor.pump(&fuel));
        try fails(error.Finished, cursor.checkpoint(deny, 4096));
        const dialog = try cursor.continuation();
        try fails(error.NoBoundary, cursor.continuation());
        try fails(error.Finished, cursor.pump(&fuel));
        try fails(error.Finished, cursor.checkpoint(deny, 4096));
        const answer = switch (own) {
            .request => |q| blk: {
                try equal(names[1], q.name);
                try equal(self.bit, q.payload);
                try equal(.bit, q.reply_kind);
                try expect(!q.nested);
                try fails(error.WrongRequest, dialog.reply(other.request, self.follow, &fuel));
                var zero: usize = 0;
                try expect(!try dialog.reply(q, self.follow, &zero));
                try expect(try dialog.reply(q, self.follow, &fuel));
                break :blk self.bit != self.follow;
            },
            .observed => |seen| blk: {
                try equal(0, seen.record.product());
                try equal(self.input, seen.record.left().bit);
                try equal(self.bit, seen.record.right().bit);
                break :blk !self.bit;
            },
            .performed => |receipt| blk: {
                try equal(2, receipt.block);
                try equal(self.bit, receipt.payload);
                try expect(receipt.attachment != other.performed.attachment);
                break :blk self.bit != self.input;
            },
            .returned => |value| blk: {
                try equal(self.bit, value);
                break :blk value;
            },
            .paused => return error.MissingEvent,
        };
        if (self.edge != .returned) try equal(answer, (try dialog.pumpObserved(&fuel)).returned);
        try equal(answer, (try dialog.terminal()).answer);
        try fails(error.Finished, dialog.pumpObserved(&fuel));
        const spent: usize = switch (self.edge) {
            .returned => 0,
            .request => 3,
            .observed => 2,
            .performed => 4,
            .paused => unreachable,
        };
        try equal(8 - spent, fuel);
    }
};

fn rejectCrossing(program: *const Program, saved: Cursor.Snapshot) !void {
    const forged = try alloc.dupe(u8, saved.bytes);
    defer alloc.free(forged);
    const tail = forged[forged.len - 24 ..];
    std.mem.writeInt(u64, tail[0..8], saved.point.endpoint.steps + 1, .little);
    std.mem.writeInt(u64, tail[8..16], saved.point.endpoint.epoch + 1, .little);
    forged[16..48].* = p.data.envelope.digest(forged[0..16], forged[48..]);
    try fails(error.NotPrivate, Cursor.decodeInert(alloc, program, forged, .{}));
}

fn migrate(
    program: *const Program,
    command: Cursor.Input,
    warm: *Cursor,
    cold: *Cursor,
    step: usize,
    ticks: usize,
) !*Cursor {
    try fails(error.NoBoundary, cold.continuation());
    const saved = try cold.checkpoint(alloc, 4096);
    defer saved.deinit();
    try equal(command, saved.point.endpoint.command);
    try equal(step, saved.point.endpoint.steps);
    try equal(command.initial_epoch + step, saved.point.endpoint.epoch);
    if (step + 1 == ticks) try rejectCrossing(program, saved);
    var wrong = saved.point;
    wrong.endpoint.epoch ^= 1;
    try fails(error.IdentityMismatch, Cursor.restore(deny, program, saved.bytes, wrong, .{}));
    const limits = Cursor.Limits{ .max_bytes = saved.bytes.len, .max_steps = step };
    if (step != 0) {
        var short = limits;
        short.max_steps -= 1;
        try fails(error.Exhausted, Cursor.restore(deny, program, saved.bytes, saved.point, short));
    }
    try fails(error.OutOfMemory, cold.checkpoint(deny, saved.bytes.len));
    var zero: usize = 0;
    try equal(Dialog.Event.paused, try cold.pump(&zero));
    try equal(Dialog.Event.paused, try warm.pump(&zero));
    const again = try cold.checkpoint(alloc, saved.bytes.len);
    defer again.deinit();
    const control = try warm.checkpoint(alloc, saved.bytes.len);
    defer control.deinit();
    try std.testing.expectEqualSlices(u8, saved.bytes, again.bytes);
    try std.testing.expectEqualSlices(u8, saved.bytes, control.bytes);
    return Cursor.restore(alloc, program, saved.bytes, saved.point, limits);
}

fn exercise(
    program: *const Program,
    cut: Dialog.Trial.Cut,
    model: Prediction,
    command: Cursor.Input,
    single: bool,
) !void {
    const warm = try Cursor.begin(alloc, program, cut.bytes, cut.point, command, .{});
    defer warm.deinit();
    var cold = try Cursor.begin(alloc, program, cut.bytes, cut.point, command, .{});
    defer cold.deinit();
    var step: usize = 0;
    while (step < model.ticks) {
        const next = try migrate(program, command, warm, cold, step, model.ticks);
        cold.deinit();
        cold = next;
        const burst = if (single) 1 else 2 + step % 3;
        const left = model.ticks - step;
        const used = @min(burst, left);
        var budget = burst;
        const direct = try warm.pump(&budget);
        try equal(burst - used, budget);
        for (1..used) |_| {
            var one: usize = 1;
            try equal(Dialog.Event.paused, try cold.pump(&one));
            try equal(0, one);
        }
        var last: usize = if (used == left) 5 else 1;
        const resumed = try cold.pump(&last);
        step += used;
        if (step == model.ticks) {
            try equal(4, last);
            try equal(model.edge, std.meta.activeTag(direct));
            try equal(model.edge, std.meta.activeTag(resumed));
            try model.finish(warm, direct, resumed);
            try model.finish(cold, resumed, direct);
        } else {
            try equal(0, last);
            try equal(Dialog.Event.paused, direct);
            try equal(Dialog.Event.paused, resumed);
        }
    }
}

test "§10.2 interleaved private checkpoints preserve the first event and its continuation" {
    const edges = [_]Event{ .request, .observed, .performed, .returned };
    for (edges) |edge| {
        for (0..4) |n| {
            const flips: u2 = @intCast(n);
            const program = try issue(edge, flips);
            defer program.deinit();
            for ([_]bool{ false, true }) |input| {
                const cut = try capture(program, input);
                defer cut.deinit();
                const choices: usize = if (edge == .request) 8 else 4;
                for (0..choices) |bits| {
                    const answer = bits & 1 != 0;
                    const model = Prediction.init(edge, flips, input, answer, bits & 4 != 0);
                    const single = bits & 2 != 0;
                    const last_start = std.math.maxInt(u64) - @as(u64, model.ticks);
                    try exercise(program, cut, model, .{
                        .identity = 1 + bits,
                        .answer = answer,
                        .capacity = capacity,
                        .initial_epoch = if (single) last_start else 7,
                    }, single);
                }
            }
        }
    }
}
