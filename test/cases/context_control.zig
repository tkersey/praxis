const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle").cleanup;
const Guard = p.run.context.Protected;
const Dialog = p.run.context.Dialog;
const Checked = p.check.context.CheckedProgram;
const d = p.data.context.calls;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;

const names = [_]Dialog.Name{@splat('C')};
const capacity: p.run.context.Capacity = .{
    .frames = 1,
    .values = 9,
    .closures = 0,
    .cells = 0,
    .records = 2,
};
const program: d.Program = .{
    .operations = 1,
    .products = &.{.{ .left = .byte, .right = .byte }},
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = .{ .record = 0 }, .output = .bit, .requests = true },
    },
    .blocks = &.{
        .{ .signature = 0, .body = &.{
            .{ .require_true = 0 },
            .{ .request = .{ .site = 0, .payload = 0 } },
        }, .result = 2 },
        .{ .signature = 1, .capture = .byte, .body = &.{
            .{ .observe = 0 },
            .{ .project = .{ .value = 0, .right = true } },
            .{ .pair = .{ .product = 0, .left = 1, .right = 3 } },
            .{ .observe = 4 },
            .{ .bit_at = .{ .value = 1, .index = 0 } },
            .{ .request = .{ .site = 0, .payload = 6 } },
            .{ .observe = 4 },
        }, .result = 7 },
        .{ .signature = 1, .capture = .byte, .body = &.{
            .{ .literal = true },
            .{ .request = .{ .site = 0, .payload = 2, .repeatable = true } },
        }, .result = 3 },
    },
};

fn exit(reason: oracle.Reason) Guard.Exit {
    return switch (reason) {
        .returned => |answer| .{ .returned = answer },
        .failed => |code| .{ .failed = code },
        .cancelled => |code| .{ .cancelled = code },
        .disposed => .disposed,
        .cleanup_failed => |code| .{ .cleanup_failed = code },
    };
}

fn checkStatus(guest: *Guard, trace: *const oracle.Trace) !void {
    const status = guest.status();
    try equal(exit(trace.root), status.root.?);
    try equal(exit(trace.primary), status.primary.?);
    try equal(trace.count - trace.finished, status.remaining);
    try std.testing.expectEqualSlices(u8, trace.secondary[0..trace.failures], status.secondary);
    var i: usize = 0;
    for (trace.visits[0..trace.count], 0..) |visit, index| {
        for (visit.cancellations[0..visit.recorded]) |reason| {
            try expect(i < status.cancellations.len);
            try equal(trace.count - index, status.cancellations[i].remaining);
            try equal(reason, status.cancellations[i].reason);
            i += 1;
        }
    }
    try equal(i, status.cancellations.len);
}

fn next(guest: *Guard) !Guard.Event {
    for (0..16) |_| {
        var fuel: usize = 1;
        const event = try guest.pump(&fuel);
        if (event != .paused) return event;
        try equal(0, fuel);
    }
    return error.NoProgress;
}

fn waiting(guest: *Guard, trace: *oracle.Trace) !Dialog.Request {
    try trace.advance();
    const visit = trace.current().?;
    const fields: [2]u8 = switch (visit.saved.?) {
        .returned => |answer| .{ 0, @intFromBool(answer) },
        .failed => |code| .{ 1, code },
        .cancelled => |code| .{ 2, code },
        .disposed => .{ 3, 0 },
        .cleanup_failed => |code| .{ 4, code },
    };
    const saved = (try next(guest)).observed.record;
    try equal(fields[0], saved.left().byte);
    try equal(fields[1], saved.right().byte);
    const captured = (try next(guest)).observed.record;
    try equal(visit.resource, captured.left().byte);
    try equal(fields[1], captured.right().byte);
    try trace.advance();
    const request = (try next(guest)).request;
    try equal(names[0], request.name);
    try equal(visit.resource & 1 != 0, request.payload);
    try checkStatus(guest, trace);
    return request;
}

fn finish(guest: *Guard, trace: *oracle.Trace, q: Dialog.Request, success: bool) !void {
    const resource = trace.current().?.resource;
    var fuel: usize = 0;
    try expect(!try guest.respond(q, .{ .value = !success }, &fuel));
    try equal(q, (try guest.pump(&fuel)).request);
    fuel = 1;
    try expect(try guest.respond(q, .{ .value = success }, &fuel));
    try equal(0, fuel);
    try trace.reply(trace.request().?, if (success) null else resource);
    try equal(resource, (try next(guest)).observed.record.left().byte);
    try checkStatus(guest, trace);
    try trace.advance();
}

fn settle(guest: *Guard, trace: *const oracle.Trace) !void {
    try expect(try next(guest) == .settled);
    try checkStatus(guest, trace);
    try guest.deinit();
}

test "§5.4 all twelve cleanup calls retain their saved exit across both yields" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    const ids = "ABCDEFGHIJKL";
    var duties: [ids.len]Guard.Duty = undefined;
    for (ids, &duties) |id, *duty| duty.* = .{ .block = 1, .resource = id };
    var bytes: [8192]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&bytes);
    const buffer = space.allocator();
    for (0..4096) |mask| {
        var trace = try oracle.Trace.start(1, .{ .returned = false }, ids, 0);
        const guest = try Guard.start(buffer, checked, true, &names, &duties, 0, capacity);
        const root = (try next(guest)).request;
        var fuel: usize = 1;
        try expect(try guest.respond(root, .{ .value = false }, &fuel));
        for (0..ids.len) |i| {
            const q = try waiting(guest, &trace);
            try finish(guest, &trace, q, mask >> @intCast(i) & 1 == 0);
        }
        try settle(guest, &trace);
        try equal(0, space.end_index);
    }
}

fn rebind(guest: *Guard, trace: *oracle.Trace, old: Dialog.Request) !Dialog.Request {
    const previous = trace.request().?;
    try guest.cancel(37);
    try trace.cancel(37);
    var fuel: usize = 2;
    const current = (try guest.pump(&fuel)).request;
    try expect(current.occurrence != old.occurrence);
    try equal(old.name, current.name);
    try equal(old.payload, current.payload);
    try fails(error.WrongRequest, trace.reply(previous, null));
    try fails(error.WrongRequest, guest.respond(old, .{ .value = true }, &fuel));
    try fails(error.WrongSort, guest.respond(current, .{ .byte = 0 }, &fuel));
    try fails(error.LogFull, guest.cancel(38));
    try fails(error.LogFull, trace.cancel(38));
    try fails(error.Unsettled, guest.deinit());
    try equal(current, (try guest.pump(&fuel)).request);
    try equal(2, fuel);
    try checkStatus(guest, trace);
    return current;
}

test "§6.3 a cancelled cleanup resumes once with its retained resource and original exit" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    for ([_]oracle.Reason{
        .{ .returned = true }, .{ .failed = 1 }, .{ .cancelled = 253 }, .disposed,
    }) |root| {
        var trace = try oracle.Trace.start(2, root, &.{ 0, 255, 255 }, 1);
        var duties = [_]Guard.Duty{
            .{ .block = 1, .resource = 0 },
            .{ .block = 1, .resource = 255 },
            .{ .block = 1, .resource = 255 },
        };
        const input = root != .failed;
        const guest = try Guard.start(alloc, checked, input, &names, &duties, 1, capacity);
        duties[2].resource = 66;
        var fuel: usize = 0;
        try expect(try guest.pump(&fuel) == .paused);
        try expect(guest.status().root == null);
        try fails(error.Unsettled, guest.deinit());
        var prior: ?Dialog.Request = null;
        if (root != .failed) {
            prior = (try next(guest)).request;
            fuel = 1;
            switch (root) {
                .returned => |answer| try expect(try guest.respond(prior.?, .{
                    .value = answer,
                }, &fuel)),
                .cancelled => |code| try guest.cancel(code),
                .disposed => try guest.dispose(),
                else => unreachable,
            }
        }
        const first = try waiting(guest, &trace);
        fuel = 1;
        if (prior) |old| {
            try fails(error.WrongRequest, guest.respond(old, .{ .value = true }, &fuel));
        }
        const live = try rebind(guest, &trace, first);
        try finish(guest, &trace, live, false);
        const second = try waiting(guest, &trace);
        try fails(error.WrongRequest, guest.respond(live, .{ .value = false }, &fuel));
        try finish(guest, &trace, second, true);
        const last = try waiting(guest, &trace);
        try finish(guest, &trace, last, false);
        try settle(guest, &trace);
    }
}

test "§6.3 reject incompatible or repeatable cleanup and reserve its workspace before entry" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    var duties: [2]Guard.Duty = @splat(.{ .block = 1, .resource = 1 });
    for ([_]usize{ 0, 2, 3 }) |bad| {
        duties[1].block = bad;
        try fails(error.InvalidCleanup, Guard.start(
            alloc,
            checked,
            true,
            &names,
            &duties,
            0,
            capacity,
        ));
    }
    duties[1].block = 1;
    var short = capacity;
    short.values -= 1;
    try fails(error.NoSpace, Guard.start(alloc, checked, true, &names, &duties, 0, short));
    short = capacity;
    short.records -= 1;
    try fails(error.NoSpace, Guard.start(alloc, checked, true, &names, &duties, 0, short));
    short.records = 0;
    try fails(error.NoSpace, Guard.start(alloc, checked, true, &names, &duties, 0, short));
}

test "§5.4 cleanup can issue every wait and rebind after the body's last question" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    const duties = [_]Guard.Duty{
        .{ .block = 1, .resource = 1 }, .{ .block = 1, .resource = 1 },
    };
    const guest = try Guard.start(alloc, checked, true, &names, &duties, 4, capacity);
    const root = (try next(guest)).request;
    var fuel: usize = 1;
    try guest.cancel(8);
    try fails(error.NotWaiting, guest.respond(root, .{ .value = false }, &fuel));
    var trace = try oracle.Trace.start(1, .{ .cancelled = 8 }, &.{ 1, 1 }, 4);
    var seen: [7]Dialog.Request = undefined;
    seen[0] = root;
    var used: usize = 1;
    for (0..2) |_| {
        var q = try waiting(guest, &trace);
        for (0..3) |step| {
            for (seen[0..used]) |stale| {
                try fails(error.WrongRequest, guest.respond(stale, .{ .value = false }, &fuel));
            }
            seen[used] = q;
            used += 1;
            if (step == 2) break;
            try guest.cancel(1);
            try trace.cancel(1);
            q = (try guest.pump(&fuel)).request;
        }
        try equal(1, fuel);
        try finish(guest, &trace, q, true);
    }
    try equal(7, used);
    try settle(guest, &trace);
}

fn acquire(a: std.mem.Allocator, checked: *const Checked) !void {
    const duty = [_]Guard.Duty{.{ .block = 1, .resource = 10 }};
    const guest = try Guard.start(a, checked, false, &names, &duty, 1, capacity);
    var trace = try oracle.Trace.start(1, .{ .failed = 1 }, &.{10}, 1);
    const q = try waiting(guest, &trace);
    try finish(guest, &trace, q, false);
    try settle(guest, &trace);
}

test "§5.4 failing allocation before acquisition and releasing an unaligned workspace" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    try std.testing.checkAllAllocationFailures(alloc, acquire, .{checked});
    var buffer: [4096]u8 align(16) = undefined;
    for (0..16) |offset| {
        var space = std.heap.FixedBufferAllocator.init(&buffer);
        const a = space.allocator();
        const prefix = try a.alloc(u8, offset);
        @memset(prefix, 21);
        try acquire(a, checked);
        try equal(offset, space.end_index);
        for (prefix) |v| try equal(21, v);
    }
}

const probes = [_]Dialog.Name{ @splat('N'), @splat('K') };

fn boundedProbe(steps: usize, halts: bool) !*const Checked {
    const blocks = try alloc.alloc(d.Block, steps + 4);
    defer alloc.free(blocks);
    blocks[0] = .{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 3 } },
        .{ .call = .{ 1, 0 } },
        .{ .close = .{ .block = 1 } },
        .{ .call = .{ 3, 2 } },
    }, .result = 4 };
    blocks[1] = .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = 1, .payload = 0 } }},
        .result = 0,
        .branch = .{ .when = 1, .target = 2 },
    };
    blocks[2] = .{
        .signature = 0,
        .body = &.{.{ .literal = true }},
        .result = 0,
        .branch = .{ .when = 1, .target = 2 },
    };
    for (blocks[3..], 3..) |*block, index| {
        const last = index + 1 == blocks.len;
        block.* = .{
            .signature = 0,
            .body = &.{
                .{ .literal = true },
                .{ .request = .{ .site = 0, .payload = 1 } },
                .{ .both = .{ 0, 2 } },
            },
            .result = if (last and halts) 0 else 3,
            .branch = .{ .when = 2, .target = if (last) index else index + 1 },
        };
    }
    return Checked.admit(alloc, .{
        .operations = probes.len,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = blocks,
    }, .{});
}

fn probeAnswer(checked: *const Checked, bit: bool, n: usize, spin: bool) !bool {
    var memory: [4096]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&memory);
    const guest = try Dialog.startLinear(space.allocator(), checked, bit, &probes, .{
        .frames = 2,
        .values = 9,
        .closures = 2,
        .cells = 0,
    });
    defer guest.deinit();
    var fuel: usize = 5 * n + 13;
    for (0..n + 1) |i| {
        const tick = (try guest.pump(&fuel)).request;
        try equal(probes[0], tick.name);
        try expect(tick.payload);
        try expect(try guest.reply(tick, i < n, &fuel));
    }
    const callback = (try guest.pump(&fuel)).request;
    try equal(probes[1], callback.name);
    try expect(try guest.reply(callback, spin, &fuel));
    if (spin) {
        for ([_]usize{ 1, 2, 128, 4096 }) |slice| {
            fuel = slice;
            try expect(try guest.pump(&fuel) == .paused);
            try equal(0, fuel);
        }
    } else {
        try equal(callback.payload, (try guest.pump(&fuel)).returned);
        try equal(0, fuel);
        try fails(error.Finished, guest.pump(&fuel));
    }
    return callback.payload;
}

test "§13.4 no finite probe cutoff justifies erasing the private bit" {
    for ([_]usize{ 0, 1, 2, 7, 31, 63, 64, 127, 256, 511 }) |cutoff| {
        const steps = cutoff + 1;
        for ([_]bool{ false, true }) |halts| {
            const checked = try boundedProbe(steps, halts);
            defer checked.deinit();
            for (0..steps + 2) |n| {
                errdefer std.debug.print("cutoff={} halts={} n={}\n", .{ cutoff, halts, n });
                const left = try probeAnswer(checked, false, n, false);
                const right = try probeAnswer(checked, true, n, false);
                try expect(!left);
                try equal(halts and n >= steps, right);
                const histories = [_]u64{ @intFromBool(left), 2 | @as(u64, @intFromBool(right)) };
                const erased = try p.factor.Restricted(1).derive(&.{}, &.{1}, .{
                    .complete = &histories,
                });
                if (halts and n >= steps) {
                    try expect(erased == .impossible);
                    try equal(3, erased.impossible.left ^ erased.impossible.right);
                    try equal(0, erased.impossible.question);
                } else {
                    try equal(0, try erased.exact.decode(0));
                }
            }
            try equal(halts, try probeAnswer(checked, true, steps, true));
        }
    }
}

fn cleanupWait(guest: *Guard) !Guard.CleanupRequest {
    var fuel: usize = 32;
    const event = try guest.pump(&fuel);
    try expect(event == .request);
    const wait = guest.pendingCleanup().?;
    try equal(event.request, wait.binding);
    return wait;
}

fn repeated(guest: *Guard, foreign: ?Guard.Acquired) !Guard.Acquired {
    var fuel: usize = 8;
    const root = (try guest.pump(&fuel)).request;
    try equal(null, guest.pendingCleanup());
    try guest.cancel(0);
    try equal(null, guest.pendingCleanup());
    try guest.cancel(1);
    var history: [4]Guard.Acquired = undefined;
    for (&history, 0..) |*answer, i| {
        const first = try cleanupWait(guest);
        try equal(names[0], first.binding.name);
        try expect(first.binding.payload);
        try expect(first.binding.reply_kind == .byte);
        for (history[0..i]) |previous| {
            try fails(error.WrongOperation, guest.respondAcquired(first.binding, previous, &fuel));
        }
        if (foreign) |other| {
            try fails(error.WrongOperation, guest.respondAcquired(first.binding, other, &fuel));
        }
        answer.* = .{ .operation = first.operation, .reply = .{ .byte = @intCast(2 * i + 1) } };
        const unspent = fuel;
        var q = first.binding;
        for (0..2) |step| {
            try guest.cancel(@intCast(step + 2));
            try fails(error.WrongRequest, guest.respondAcquired(q, answer.*, &fuel));
            const fresh = try cleanupWait(guest);
            try equal(first.operation, fresh.operation);
            q = fresh.binding;
        }
        try fails(error.WrongRequest, guest.respondAcquired(root, answer.*, &fuel));
        try fails(error.WrongRequest, guest.respondAcquired(first.binding, answer.*, &fuel));
        try fails(error.WrongSort, guest.respondAcquired(q, .{
            .operation = first.operation,
            .reply = .{ .value = true },
        }, &fuel));
        if (i == history.len - 1) try fails(error.LogFull, guest.cancel(4));
        try equal(unspent, fuel);
        var none: usize = 0;
        try expect(!try guest.respondAcquired(q, answer.*, &none));
        try equal(q, guest.pendingCleanup().?.binding);
        try expect(try guest.respondAcquired(q, answer.*, &fuel));
        try fails(error.NotWaiting, guest.respondAcquired(q, answer.*, &fuel));
        try equal(unspent - 1, fuel);
        if (i % 2 != 0) {
            var walk: usize = 8;
            const pair = (try guest.pump(&walk)).observed.record;
            try equal(2 * i - 1, pair.left().byte);
            try equal(2 * i + 1, pair.right().byte);
        }
        try equal(null, guest.pendingCleanup());
    }
    fuel = 8;
    try expect(try guest.pump(&fuel) == .settled);
    try equal(Guard.Exit{ .cancelled = 0 }, guest.status().primary.?);
    try equal(9, guest.status().cancellations.len);
    try equal(0, guest.status().secondary.len);
    return history[0];
}

test "§5.4 identical requests at distinct instructions, acquisitions and owners stay distinct" {
    const checked = try Checked.admit(alloc, .{
        .replies = &.{.byte},
        .products = &.{.{ .left = .byte, .right = .byte }},
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .{ .record = 0 }, .output = .bit, .requests = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0 } },
            }, .result = 0 },
            .{ .signature = 1, .capture = .byte, .body = &.{
                .{ .literal = true },
                .{ .request = .{ .site = 0, .payload = 2 } },
                .{ .request = .{ .site = 0, .payload = 2 } },
                .{ .pair = .{ .product = 0, .left = 3, .right = 4 } },
                .{ .observe = 5 },
                .{ .bit_at = .{ .value = 4, .index = 0 } },
            }, .result = 7 },
        },
    }, .{});
    defer checked.deinit();
    const duties: [2]Guard.Duty = @splat(.{ .block = 1, .resource = 31 });
    var old: ?Guard.Acquired = null;
    var bytes: [4096]u8 = undefined;
    for (0..2) |_| {
        var storage = std.heap.FixedBufferAllocator.init(&bytes);
        const allocator = storage.allocator();
        const guest = try Guard.start(allocator, checked, true, names[0..1], &duties, 9, .{
            .frames = 1,
            .values = 8,
            .records = 2,
            .closures = 0,
            .cells = 0,
        });
        old = try repeated(guest, old);
        try guest.deinit();
        try equal(0, storage.end_index);
    }
}

const Step = enum { install, saved, compute, resource, request, reply, finish };
const visit_steps = [_]Step{
    .install, .saved,   .compute, .compute,  .resource,
    .compute, .request, .reply,   .resource, .finish,
};

comptime {
    var waiting_for_reply = false;
    for (visit_steps, 0..) |step, i| {
        if ((step == .reply) != waiting_for_reply) @compileError("missing reply or request");
        if ((step == .install) != (i == 0)) @compileError("each duty starts once");
        if ((step == .finish) != (i + 1 == visit_steps.len)) @compileError("no path to rest");
        waiting_for_reply = step == .request;
    }
}

fn interrupt(guest: *Guard, trace: *oracle.Trace, reason: u8) !void {
    const before = guest.pendingCleanup();
    trace.cancel(reason) catch |err| {
        try fails(err, guest.cancel(reason));
        try equal(before, guest.pendingCleanup());
        return checkStatus(guest, trace);
    };
    try guest.cancel(reason);
    if (before) |old| {
        const fresh = guest.pendingCleanup().?;
        try equal(old.operation, fresh.operation);
        var fuel: usize = 1;
        try fails(error.WrongRequest, guest.respond(old.binding, .{ .value = true }, &fuel));
        try equal(1, fuel);
    }
    try checkStatus(guest, trace);
}

fn cleanupStep(guest: *Guard, trace: *oracle.Trace, step: Step, success: bool) !void {
    const resource = trace.current().?.resource;
    var fuel: usize = 0;
    const idle = try guest.pump(&fuel);
    if (step == .reply) {
        const q = guest.pendingCleanup().?.binding;
        try equal(q, idle.request);
        fuel = 1;
        try expect(try guest.respond(q, .{ .value = success }, &fuel));
        try trace.reply(trace.request().?, if (success) null else resource);
        try fails(error.NotWaiting, guest.respond(q, .{ .value = true }, &fuel));
    } else {
        try expect(idle == .paused);
        try equal(null, guest.pendingCleanup());
        fuel = 1;
        const event = try guest.pump(&fuel);
        switch (step) {
            .install => {
                try expect(event == .paused);
                try trace.advance();
            },
            .saved => {
                const fields = event.observed.record;
                const saved = trace.current().?.saved.?;
                try equal(@as(u8, if (saved == .returned) 0 else 4), fields.left().byte);
                const code: u8 = if (saved == .returned) 1 else saved.cleanup_failed;
                try equal(code, fields.right().byte);
            },
            .compute => try expect(event == .paused),
            .resource => try equal(resource, event.observed.record.left().byte),
            .request => {
                try trace.advance();
                try equal(resource & 1 != 0, event.request.payload);
                try equal(event.request, guest.pendingCleanup().?.binding);
            },
            .reply => unreachable,
            .finish => {
                try trace.advance();
                if (trace.current() == null) {
                    try expect(event == .settled);
                } else try expect(event == .paused);
            },
        }
    }
    try equal(0, fuel);
    try checkStatus(guest, trace);
}

test "§5.4 and §6.3 cancellations at every pair of cuts across two duties" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    const duties = [_]Guard.Duty{
        .{ .block = 1, .resource = 1 }, .{ .block = 1, .resource = 2 },
    };
    const schedule = visit_steps ++ visit_steps;
    const cuts = schedule.len + 1;
    var bytes: [4096]u8 align(16) = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&bytes);
    for (0..cuts * cuts * 3 * 4) |seed| {
        const points = [_]usize{ seed % cuts, seed / cuts % cuts };
        const limit = seed / (cuts * cuts) % 3;
        const mask = seed / (cuts * cuts * 3);
        var trace = try oracle.Trace.start(1, .{ .returned = true }, &.{ 1, 2 }, limit);
        const a = storage.allocator();
        const guest = try Guard.start(a, checked, true, &names, &duties, limit, capacity);
        const q = (try next(guest)).request;
        var fuel: usize = 2;
        try expect(try guest.respond(q, .{ .value = true }, &fuel));
        try expect(try guest.pump(&fuel) == .paused);
        for (0..cuts) |i| {
            errdefer std.debug.print("seed={} cut={} trace={any}\n", .{ seed, i, trace });
            try checkStatus(guest, &trace);
            for (points, 0..) |cut, reason| {
                if (cut == i) try interrupt(guest, &trace, @intCast(reason));
            }
            try fails(error.AlreadyExiting, guest.dispose());
            if (i == schedule.len) break;
            const success = mask >> @intCast(i / visit_steps.len) & 1 == 0;
            try cleanupStep(guest, &trace, schedule[i], success);
        }
        try settle(guest, &trace);
        try equal(0, storage.end_index);
    }
}

test "§5.4 a full body workspace still releases every resource on disposal" {
    var blocks = program.blocks[0..3].*;
    blocks[0].body = &.{
        .{ .byte = 1 },
        .{ .byte = 2 },
        .{ .pair = .{ .product = 0, .left = 1, .right = 2 } },
        .{ .pair = .{ .product = 0, .left = 1, .right = 2 } },
        .{ .pair = .{ .product = 0, .left = 1, .right = 2 } },
    };
    blocks[0].result = 0;
    blocks[2].body = &.{ .{ .literal = false }, .{ .require_true = 2 } };
    blocks[2].result = 2;
    var source = program;
    source.blocks = &blocks;
    const checked = try Checked.admit(alloc, source, .{});
    defer checked.deinit();
    const duties = [_]Guard.Duty{
        .{ .block = 1, .resource = 1 }, .{ .block = 2, .resource = 2 },
    };
    const guest = try Guard.start(alloc, checked, true, &names, &duties, 0, capacity);
    var fuel: usize = 20;
    try fails(error.NoSpace, guest.pump(&fuel));
    try equal(null, guest.status().root);
    try equal(2, guest.status().remaining);
    try guest.dispose();
    try equal(3, (try next(guest)).observed.record.left().byte);
    try equal(1, (try next(guest)).observed.record.left().byte);
    const q = (try next(guest)).request;
    try expect(try guest.respond(q, .{ .value = false }, &fuel));
    try equal(1, (try next(guest)).observed.record.left().byte);
    try expect(try next(guest) == .settled);
    try expect(guest.status().primary.? == .disposed);
    try std.testing.expectEqualSlices(u8, &.{ 2, 1 }, guest.status().secondary);
    try guest.deinit();
}
