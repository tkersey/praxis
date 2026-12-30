const std = @import("std");
const p = @import("praxis");
const Dialog = p.run.context.Dialog;
const Checked = p.check.context.CheckedProgram;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const names = [_]Dialog.Name{
    @splat('p'),
    @splat('s'),
    @splat('y'),
    @splat('X'),
    @splat('Y'),
    @splat('Z'),
};

const Route = enum { x, y, z };
const choices = [3][2][2]Route{
    .{ .{ .y, .z }, .{ .y, .y } },
    .{ .{ .x, .x }, .{ .x, .z } },
    .{ .{ .x, .x }, .{ .y, .y } },
};

const Trace = struct {
    seen: [2 + choices.len * 8 * 2 * 3 + 2]@FieldType(Dialog.Request, "occurrence") = undefined,
    count: usize = 0,
    receivers: [choices.len * 8 * 2 + 3]Dialog.Attachment = undefined,
    performed: usize = 0,
    prior_yield: ?Dialog.Request = null,

    fn dispatch(self: *Trace, guest: *Dialog, block: usize, state: bool) !void {
        var fuel: usize = 128;
        const next = try guest.pumpObserved(&fuel);
        try expect(next == .performed);
        const receipt = next.performed;
        try equal(block, receipt.block);
        try equal(state, receipt.payload);
        for (self.receivers[0..self.performed]) |prior| try expect(prior != receipt.attachment);
        self.receivers[self.performed] = receipt.attachment;
        self.performed += 1;
    }

    fn take(self: *Trace, guest: *Dialog, site: usize, payload: bool) !Dialog.Request {
        var fuel: usize = 128;
        const next = try guest.pumpObserved(&fuel);
        try expect(next == .request);
        const r = next.request;
        try equal(names[site], r.name);
        try equal(payload, r.payload);
        try expect(r.reply_kind == .bit and !r.nested);
        for (self.seen[0..self.count]) |prior| try expect(prior != r.occurrence);
        self.seen[self.count] = r.occurrence;
        self.count += 1;
        return r;
    }

    fn answer(self: *Trace, guest: *Dialog, site: usize, payload: bool, bit: bool) !void {
        const r = try self.take(guest, site, payload);
        var fuel: usize = 1;
        if (site == 2) {
            if (self.prior_yield) |stale| {
                try std.testing.expectError(error.WrongRequest, guest.reply(stale, bit, &fuel));
                try equal(1, fuel);
            }
            self.prior_yield = r;
        }
        try expect(try guest.reply(r, bit, &fuel));
    }

    fn invoke(
        self: *Trace,
        trial: *const Dialog.Trial,
        unavailable: usize,
        receiver: usize,
        state: bool,
    ) !void {
        const guest = try trial.forkUnder(alloc, true, receiver, .{});
        defer guest.deinit();
        const route = choices[unavailable][receiver][@intFromBool(state)];
        try self.answer(guest, 2, true, state);
        try self.dispatch(guest, 3 + receiver, state);
        try self.answer(guest, 3 + receiver, state, receiver == unavailable);
        try self.answer(guest, 5, route == .z, false);
        try finish(guest, route == .y);
    }
};

fn finish(guest: *Dialog, bit: bool) !void {
    var fuel: usize = 128;
    try equal(Dialog.Event{ .returned = bit }, try guest.pumpObserved(&fuel));
}

const start_request = p.data.context.calls.Block{
    .signature = 0,
    .capture = .cell,
    .body = &.{
        .{ .literal = false },
        .{ .write = .{ 1, 2 } },
        .{ .request = .{
            .site = 1,
            .payload = 0,
            .repeatable = true,
            .successor_target = .performer,
        } },
    },
    .result = 4,
};

const route_entry = p.data.context.calls.Block{
    .signature = 0,
    .body = &.{
        .{ .request = .{ .site = 0, .payload = 0 } }, // prefix
        .{ .fresh = 1 },
        .{ .fresh = 0 },
        .{ .close = .{ .block = 1, .capture = 2 } },
        .{ .close = .{ .block = 2, .capture = 3 } },
        .{ .close = .{ .block = 3 } },
        .{ .close = .{ .block = 4 } },
        .{
            .handle = .{
                .body = 4,
                .argument = 1,
                .clause = 5,
                .successors = .{ .first = 6, .count = 2 },
            },
        },
        .{ .read = 2 },
        .{ .xor_bits = .{ 8, 9 } },
        .{ .negate = 10 },
    },
    .result = 11,
};

fn example() p.data.context.calls.Program {
    return .{
        .operations = names.len,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            route_entry,
            .{
                .signature = 1,
                .capture = .cell,
                .body = &.{
                    .{ .perform = 0 }, // start
                    .{ .read = 1 },
                    .{ .xor_bits = .{ 2, 3 } },
                    .{ .write = .{ 1, 4 } },
                    .{ .request = .{ .site = 2, .payload = 4 } }, // yield(go) supplies state
                    .{ .perform = 6 }, // propose(state)
                },
                .result = 7,
            },
            .{
                .signature = 0,
                .capture = .cell,
                .body = &.{.{ .read = 1 }},
                .result = 0,
                .branch = .{ .when = 2, .target = 5 },
            },
            .{
                .signature = 0,
                .body = &.{
                    .{ .request = .{ .site = 3, .payload = 0 } }, // HX asks only about X
                    .{ .both = .{ 0, 1 } },
                    .{ .request = .{ .site = 5, .payload = 2 } },
                    .{ .negate = 0 },
                    .{ .both = .{ 1, 4 } }, // is-Y
                },
                .result = 5,
            },
            .{
                .signature = 0,
                .body = &.{
                    .{ .request = .{ .site = 4, .payload = 0 } }, // HY asks only about Y
                    .{ .both = .{ 0, 1 } },
                    .{ .request = .{ .site = 5, .payload = 2 } },
                    .{ .negate = 1 }, // is-Y
                },
                .result = 4,
            },
            start_request,
        },
    };
}

test "E1 in memory: HX and HY choose routes after the same captured start" {
    const program = try Checked.admit(alloc, example(), .{});
    defer program.deinit();
    const original = try Dialog.start(alloc, program, true, &names, .{});
    defer original.deinit();
    var trace: Trace = .{};
    try trace.answer(original, 0, true, false);
    try trace.dispatch(original, 2, false);
    const trial = try original.capture(try trace.take(original, 1, false));
    try std.testing.expectError(error.NoSuccessor, trial.forkUnder(alloc, true, 2, .{}));

    for (0..choices.len) |unavailable| {
        for (0..8) |bits| {
            const first = bits & 1;
            const order = [_]usize{ first, 1 - first };
            const states = [_]bool{ bits & 2 != 0, bits & 4 != 0 };
            for (order, states) |receiver, state| {
                try trace.invoke(trial, unavailable, receiver, state);
            }
        }
    }

    for ([_]bool{ false, true }) |state| {
        const plain = try trial.fork(alloc, true, .{});
        defer plain.deinit();
        try trace.answer(plain, 2, true, state);
        try trace.dispatch(plain, 2, state);
        try finish(plain, state);
    }
    try equal(trace.seen.len, trace.count);
    try equal(trace.receivers.len, trace.performed);
}

fn unchanged(trial: *const Dialog.Trial, expected: []const u8) !void {
    const current = try trial.checkpoint(alloc, expected.len);
    defer current.deinit();
    try std.testing.expectEqualSlices(u8, expected, current.bytes);
}

fn issue(a: std.mem.Allocator, limit: usize) !*const Checked {
    return Checked.issueRuntime(a, example(), .{}, .{
        .promise = "E1 private multi-shot",
        .rules = "literal",
        .observations = "route and receiving attachment",
        .dependencies = "",
    }, limit);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    const program = try issue(init.gpa, 4096);
    defer program.deinit();
    const runtime = program.runtime() orelse return error.MissingRuntime;
    const original = try Dialog.start(init.gpa, program, true, &names, .{});
    defer original.deinit();
    var trace: Trace = .{};
    try trace.answer(original, 0, true, false);
    try trace.dispatch(original, 2, false);
    const trial = try original.capture(try trace.take(original, 1, false));
    const snapshot = try trial.checkpoint(init.gpa, 4096);
    defer snapshot.deinit();
    var output = try std.Io.Dir.cwd().createFileAtomic(init.io, args[1], .{ .replace = true });
    defer output.deinit(init.io);
    try output.file.writeStreamingAll(init.io, runtime.bytes);
    try output.file.writeStreamingAll(init.io, snapshot.bytes);
    try output.replace(init.io);
}

test "E1 graph schedules retain both choices across a cold restore between invocations" {
    for (0..choices.len) |unavailable| {
        for (0..16) |bits| {
            const first = bits & 1;
            const a = bits & 2 != 0;
            const b = bits & 4 != 0;
            var trace: Trace = .{};
            var code: [4096]u8 = undefined;
            var cut: [4096]u8 = undefined;
            const saved = cold: {
                const program = try issue(alloc, code.len);
                defer program.deinit();
                const original = try Dialog.start(alloc, program, true, &names, .{});
                defer original.deinit();
                try trace.answer(original, 0, true, false);
                try trace.dispatch(original, 2, false);
                const trial = try original.capture(try trace.take(original, 1, false));
                const snapshot = try trial.checkpoint(alloc, cut.len);
                defer snapshot.deinit();
                const bytes = cut[0..snapshot.bytes.len];
                @memcpy(bytes, snapshot.bytes);
                try trace.invoke(trial, unavailable, first, a);
                try unchanged(trial, bytes);
                if (bits & 8 == 0) {
                    try trace.invoke(trial, unavailable, 1 - first, b);
                    try unchanged(trial, bytes);
                    continue;
                }
                const image = program.runtime().?;
                const runtime = code[0..image.bytes.len];
                @memcpy(runtime, image.bytes);
                break :cold .{
                    .runtime = runtime,
                    .identity = image.identity,
                    .bytes = bytes,
                    .point = snapshot.point,
                };
            };
            const next = try p.check.context.admit(alloc, saved.runtime, saved.identity, .{});
            defer next.deinit();
            const input = code[0..saved.bytes.len];
            @memcpy(input, saved.bytes);
            const restored = try Dialog.Trial.restore(alloc, next, input, saved.point, .{});
            defer restored.deinit();
            @memset(&code, 0);
            try unchanged(restored.trial(), saved.bytes);
            try trace.invoke(restored.trial(), unavailable, 1 - first, b);
            try unchanged(restored.trial(), saved.bytes);
        }
    }
}

test "body and return captures restore when the alternative path reaches a cycle" {
    const branch: p.data.context.calls.Block = .{
        .signature = 0,
        .body = &.{},
        .result = 0,
        .branch = .{ .when = 0, .target = 4 },
    };
    for ([_]bool{ false, true }) |shallow| {
        const program = try Checked.issueRuntime(alloc, .{
            .operations = 1,
            .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
            .blocks = &.{
                .{ .signature = 0, .body = &.{
                    .{ .close = .{ .block = if (shallow) 1 else 3 } },
                    .{ .close = .{ .block = 2 } },
                    .{ .close = .{ .block = if (shallow) 3 else 1 } },
                    .{ .handle = .{
                        .body = 1,
                        .argument = 0,
                        .clause = 2,
                        .on_return = 3,
                        .allow_shallow = true,
                    } },
                }, .result = 4 },
                .{ .signature = 0, .body = &.{
                    .{ .request = .{ .site = 0, .payload = 0 } },
                    .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
                }, .result = 2 },
                .{ .signature = 0, .body = &.{}, .result = 0 },
                branch,
                branch,
            },
        }, .{}, .{
            .promise = "private body and return captures",
            .rules = "literal",
            .observations = "body result",
            .dependencies = "",
        }, 4096);
        defer program.deinit();
        const guest = try Dialog.start(alloc, program, false, names[0..1], .{});
        defer guest.deinit();
        var trace: Trace = .{};
        const first = try trace.take(guest, 0, false);
        var fuel: usize = 1;
        try expect(if (shallow)
            try guest.replyShallow(first, .{ .value = true }, &fuel)
        else
            try guest.reply(first, true, &fuel));
        const trial = try guest.capture(try trace.take(guest, 0, true));
        const saved = try trial.checkpoint(alloc, 4096);
        defer saved.deinit();
        const warm = try trial.fork(alloc, true, .{});
        defer warm.deinit();
        try finish(warm, true);
        const restored = try Dialog.Trial.restore(alloc, program, saved.bytes, saved.point, .{});
        defer restored.deinit();
        try unchanged(restored.trial(), saved.bytes);
        const cold = try restored.trial().fork(alloc, true, .{});
        defer cold.deinit();
        try finish(cold, true);
    }
}

test "one attachment per installation even with the same clause and frame depth" {
    const program = try p.check.context.CheckedProgram.admit(alloc, .{
        .operations = 0,
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 2 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
                .{ .handle = .{ .body = 1, .argument = 3, .clause = 2 } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{ .{ .perform = 0 }, .{ .perform = 1 } }, .result = 2 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{});
    defer program.deinit();
    var remaining: usize = 64;
    const ordinary = try Dialog.start(alloc, program, true, &.{}, .{});
    defer ordinary.deinit();
    try equal(Dialog.Progress{ .returned = true }, try ordinary.pump(&remaining));
    var seen: [4]Dialog.Attachment = undefined;
    for (0..2) |iteration| {
        const guest = try Dialog.start(alloc, program, true, &.{}, .{});
        defer guest.deinit();
        var fuel: usize = 64;
        for (0..2) |i| {
            const receipt = (try guest.pumpObserved(&fuel)).performed;
            try equal(2, receipt.block);
            try expect(receipt.payload);
            const index = iteration * 2 + i;
            for (seen[0..index]) |prior| try expect(prior != receipt.attachment);
            seen[index] = receipt.attachment;
            var zero: usize = 0;
            try equal(Dialog.Event.paused, try guest.pumpObserved(&zero));
            try equal(receipt, (try guest.pumpObserved(&fuel)).performed);
        }
        try equal(Dialog.Event{ .returned = true }, try guest.pumpObserved(&fuel));
        try equal(remaining, fuel);
    }
    const short = try Dialog.start(alloc, program, true, &.{}, .{ .frames = 2 });
    defer short.deinit();
    var fuel: usize = 64;
    try std.testing.expectError(error.NoSpace, short.pumpObserved(&fuel));
    try std.testing.expectError(error.NoSpace, short.pumpObserved(&fuel));
}

test "fork distinguishes copied and nested installations of one closure" {
    const program = try p.check.context.CheckedProgram.admit(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 3 } },
                .{ .close = .{ .block = 1, .capture = 1 } },
                .{ .handle = .{ .body = 2, .argument = 0, .clause = 1 } },
            }, .result = 3 },
            .{
                .signature = 1,
                .capture = .{ .function = 0 },
                .body = &.{
                    .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                    .{ .perform = 2 },
                    .{ .close = .{ .block = 2 } },
                    .{ .handle = .{ .body = 4, .argument = 3, .clause = 1 } },
                    .{ .call = .{ 1, 5 } }, // A direct call has no dispatch receipt.
                    .{ .perform = 6 },
                },
                .result = 7,
            },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{});
    defer program.deinit();
    const source = try Dialog.start(alloc, program, false, names[0..1], .{});
    defer source.deinit();
    var budget: usize = 64;
    const trial = try source.capture((try source.pump(&budget)).request);
    var seen: [4]Dialog.Attachment = undefined;
    for (0..2) |i| {
        const fork = try trial.fork(alloc, true, .{});
        defer fork.deinit();
        var fuel: usize = 128;
        const outer = (try fork.pumpObserved(&fuel)).performed;
        const inner = (try fork.pumpObserved(&fuel)).performed;
        for ([_]Dialog.Receipt{ outer, inner }, 0..) |dispatch, j| {
            try equal(3, dispatch.block);
            try expect(dispatch.payload);
            const index = 2 * i + j;
            for (seen[0..index]) |prior| try expect(prior != dispatch.attachment);
            seen[index] = dispatch.attachment;
        }
        try equal(outer, (try fork.pumpObserved(&fuel)).performed);
        try finish(fork, true);
    }
}

const World = struct {
    routes: [2]Route,
    handlers: [3]u2,
};
const worlds = [_]World{
    .{ .routes = .{ .y, .z }, .handlers = .{ 1, 0, 0 } },
    .{ .routes = .{ .x, .z }, .handlers = .{ 0, 1, 0 } },
    .{ .routes = .{ .x, .y }, .handlers = .{ 0, 3, 0 } },
};

fn observe(
    plan: *const p.check.CheckedPlan,
    start: p.run.Cut,
    unavailable: usize,
    show: bool,
    receiver: u16,
    state: u16,
) !void {
    const world = worlds[unavailable];
    var manual = @import("conventional").Scoped{
        .handlers = world.handlers,
        .outer = false,
        .show_receiver = show,
    };
    const selected = try p.run.step(plan, start, receiver);
    try equal(manual.step(receiver), selected.output);
    const reply = try p.run.step(plan, selected.cut, 2 + state);
    try equal(manual.step(2 + state), reply.output);
    try equal(5, (try p.run.view(plan, reply.cut)).sort);
    const value = reply.output - 2;
    try equal(choices[unavailable][receiver][state], world.routes[value & 1]);
    try equal(if (show) receiver else 0, value >> 1);
}

test "E1 finite suffix distinguishes the next receiver even when final routes agree" {
    for (worlds, 0..) |world, unavailable| {
        for ([_]bool{ false, true }) |show| {
            var bytes: [512]u8 = undefined;
            const image = try p.compiler.compileScope(alloc, .{
                .handlers = world.handlers,
                .target = .scoped,
                .show_receiver = show,
            }, .{}, &bytes);
            for (0..16) |bits| {
                const first: u16 = @intCast(bits & 1);
                const a: u16 = @intCast((bits >> 1) & 1);
                const b: u16 = @intCast((bits >> 2) & 1);
                var saved: [p.run.cut_size]u8 = undefined;
                {
                    const plan = try p.check.admit(alloc, image.bytes, image.entry.identity, .{});
                    defer plan.deinit();
                    const start = try p.run.enter(plan, image.entry);
                    if (bits == 0) {
                        const hx = try p.run.step(plan, start, 0);
                        const hy = try p.run.step(plan, start, 1);
                        var witness = (try p.quotient.separate(
                            alloc,
                            plan.machine(),
                            hx.cut.class,
                            hy.cut.class,
                            .{},
                        )) orelse
                            return error.MergedReceivers;
                        defer witness.deinit();
                        try equal(1, witness.actions.len);
                        const zero_differs = show or unavailable == 2;
                        for ([_]u16{ 2, 3 }) |action| {
                            const x = try p.run.step(plan, hx.cut, action);
                            const y = try p.run.step(plan, hy.cut, action);
                            try equal(zero_differs or action == 3, x.output != y.output);
                        }
                        try expect(
                            witness.actions[0] == 3 or (zero_differs and witness.actions[0] == 2),
                        );
                    }
                    _ = try p.run.freeze(plan, start, &saved);
                    try observe(plan, start, unavailable, show, first, a);
                    if (bits & 8 == 0) {
                        try observe(plan, start, unavailable, show, 1 - first, b);
                        continue;
                    }
                }
                const next = try p.check.admit(alloc, image.bytes, image.entry.identity, .{});
                defer next.deinit();
                try observe(next, try p.run.restore(next, &saved), unavailable, show, 1 - first, b);
            }
        }
    }
}
