const std = @import("std");
const l = @import("praxis").language;
const b = l.boolean;
const equal = std.testing.expectEqual;
const bytes = std.testing.expectEqualSlices;
const fails = std.testing.expectError;

const xor_port = "PXP1\x0a" ++
    "\x05\x09\x06\x0a" ++
    "\x09\x05\x0a\x06" ++
    "\x06\x0a\x05\x09" ++
    "\x0a\x06\x09\x05";
const identity = "PXC1\x00\x00\x01";
const complement = "PXC1\x01\x01\x00";

test "§4.6 a restored component can share a nominal without sharing a binder" {
    const port = try b.port(l.Term.xor(), 10);
    try bytes(u8, xor_port, &port);
    inline for (.{ l.Slot.first, l.Slot.second }) |start| {
        const forward = start == .first;
        const saved = blk: {
            var creator = b.Linker.init(std.testing.allocator);
            defer creator.deinit();
            const source = try creator.open(&port, null);
            const component = if (forward) identity else complement;
            try source.fill(source.hole(start), source.nominal(), component);
            break :blk source.freeze();
        };
        const tail = if (forward) "\x01\x04\x02" else "\x04\x02\x02";
        try bytes(u8, "PXL1" ++ xor_port ++ tail, &saved);

        var world = b.Linker.init(std.testing.allocator);
        defer world.deinit();
        const target = try world.restore(xor_port, &saved, null);
        const fresh = try world.restore(xor_port, &saved, null);
        const peer = try world.restore(xor_port, &saved, target.nominal());
        try equal(target.nominal(), peer.nominal());
        try std.testing.expect(target.nominal() != fresh.nominal());
        if (forward) {
            try equal(4, target.status().missing_second);
        } else {
            try equal(2, target.status().missing_first);
        }

        const last: l.Slot = if (forward) .second else .first;
        const component = if (forward) complement else identity;
        const hole = target.hole(last);
        try fails(error.Incomplete, target.respond(1));
        try fails(error.WrongNominal, target.fill(hole, fresh.nominal(), component));
        try fails(error.WrongBinder, target.fill(peer.hole(last), peer.nominal(), component));
        try bytes(u8, &saved, &target.freeze());
        try target.fill(hole, peer.nominal(), component);
        try equal(l.Status.waiting, target.status());
        try equal(1, try target.respond(1));
        try bytes(u8, "PXL1" ++ xor_port ++ "\x01\x02\x01", &target.freeze());
        try bytes(u8, &saved, &peer.freeze());
    }
}

test "§15.1 observing the late reply restores a choice after erasure" {
    const erased = try b.port(try l.Term.init(&.{ .zero, .first }), 9);
    const observed = try b.port(try l.Term.init(&.{ .zero, .first, .reply, .xor_bits }), 9);
    var world = b.Linker.init(std.testing.allocator);
    defer world.deinit();
    const hidden = try world.open(&erased, null);
    const visible = try world.open(&observed, null);
    for ([_]*b.Instance{ hidden, visible }) |instance| {
        try instance.fill(instance.hole(.second), instance.nominal(), "PXC1\x01\x00\x00");
    }
    try equal(0, hidden.status().missing_first);
    try equal(3, visible.status().missing_first);
    try fails(error.Blocked, hidden.fill(hidden.hole(.first), hidden.nominal(), identity));
    try visible.fill(visible.hole(.first), visible.nominal(), identity);
    const pending = visible.freeze();
    try fails(error.WrongPort, world.restore(&erased, &pending, null));
    for ([_]u1{ 0, 1 }) |reply| {
        const restored = try world.restore(&observed, &pending, null);
        try equal(reply, try restored.respond(reply));
    }
}

fn writeComponent(slot: l.Slot, vector: u2) [7]u8 {
    return "PXC1".* ++ [_]u8{ if (slot == .first) 0 else 1, vector >> 1, vector & 1 };
}

fn partial(world: *b.Linker, image: []const u8, slot: l.Slot, vector: u2) !*b.Instance {
    const instance = try world.open(image, null);
    try instance.fill(instance.hole(slot), instance.nominal(), &writeComponent(slot, vector));
    return instance;
}

test "§2.3 either binding order preserves every permitted late answer across restore" {
    try checkBindings(l.Term.xor(), xor);
    try checkBindings(try l.Term.init(&.{ .reply, .second, .first }), compose);
}

fn xor(x: usize, y: usize) usize {
    return x ^ y;
}

fn compose(x: usize, y: usize) usize {
    return switch (x) {
        0 => 0,
        1 => y,
        2 => 3 ^ y,
        3 => 3,
        else => unreachable,
    };
}

fn checkBindings(term: l.Term, comptime expected: fn (usize, usize) usize) !void {
    for (0..16) |mask| {
        const image = try b.port(term, @intCast(mask));
        for ([_]l.Slot{ .first, .second }) |start| for (0..4) |x| for (0..4) |y| {
            const forward = start == .first;
            const last: l.Slot = if (forward) .second else .first;
            const initial: u2 = @intCast(if (forward) x else y);
            const before = blk: {
                var creator = b.Linker.init(std.testing.allocator);
                defer creator.deinit();
                break :blk (try partial(&creator, &image, start, initial)).freeze();
            };
            var world = b.Linker.init(std.testing.allocator);
            defer world.deinit();
            const direct = try partial(&world, &image, start, initial);
            const restored = try world.restore(&image, &before, null);
            const candidate: u2 = @intCast(if (forward) y else x);
            const answers = expected(x, y);
            const demand = (@as(usize, 1) << @intCast(answers >> 1)) |
                (@as(usize, 4) << @intCast(answers & 1));
            try equal(demand, image[5 + 4 * x + y]);
            const permitted = mask & demand == demand;
            for ([_]*b.Instance{ direct, restored }) |state| {
                const status = state.status();
                const remaining = if (forward) status.missing_second else status.missing_first;
                try equal(permitted, remaining & (@as(u4, 1) << candidate) != 0);
                const fill = writeComponent(last, candidate);
                const outcome = state.fill(state.hole(last), state.nominal(), &fill);
                if (!permitted) {
                    try fails(error.Blocked, outcome);
                    try bytes(u8, &before, &state.freeze());
                    continue;
                }
                try outcome;
                const armed = state.freeze();
                for ([_]u1{ 0, 1 }) |r| {
                    const copy = try world.restore(&image, &armed, null);
                    const answer: u1 = @truncate(answers >> ~r);
                    const direct_bit = try term.evaluate(@intCast(x), @intCast(y), r);
                    try equal(answer, direct_bit);
                    try equal(answer, try copy.respond(r));
                    const done = try world.restore(&image, &copy.freeze(), null);
                    try equal(answer, done.status().returned);
                    try equal(answer, try done.respond(r));
                    try fails(error.Conflict, done.respond(~r));
                    try bytes(u8, &copy.freeze(), &done.freeze());
                }
            }
        };
    }
}

test "§4.6 restore checks all 2400 assignments of two literal offers" {
    const offers = [_][16]u8{
        xor_port[5..].*,
        .{ 5, 5, 5, 5, 5, 9, 6, 10, 10, 6, 9, 5, 10, 10, 10, 10 },
    };
    const programs = [_][]const u8{ "\x05\x01\x04\x01\x05\x07", "\x03\x01\x05\x04" };
    for (offers, programs) |cells, program| for (0..16) |mask| {
        const port = "PXP1".* ++ [_]u8{@intCast(mask)} ++ cells;
        var world = b.Linker.init(std.testing.allocator);
        defer world.deinit();
        for (0..5) |x| for (0..5) |y| for (0..3) |reply| {
            const wire = "PXL1".* ++ port ++ [_]u8{ @intCast(x), @intCast(y), @intCast(reply) };
            const result = world.restore(&port, &wire, null);
            var legacy: [l.record_size]u8 = undefined;
            legacy[0..8].* = "PXB1".* ++ port[4..5].* ++ wire[25..28].*;
            const record = legacy[0 .. 8 + program.len];
            @memcpy(record[8..], program);
            const typed = l.Residual.restore(record);
            if (x == 4 or y == 4) {
                if (reply != 2) {
                    try fails(error.Incomplete, result);
                    try fails(error.Incomplete, typed);
                    continue;
                }
            } else {
                const demand = cells[4 * x + y];
                if (demand & mask != demand) {
                    try fails(error.Blocked, result);
                    try fails(error.Blocked, typed);
                    continue;
                }
                if (reply != 2) {
                    const yes: u8 = if (reply == 0) 2 else 8;
                    const answer: u1 = @intFromBool(demand & yes != 0);
                    try equal(answer, (try result).status().returned);
                }
            }
            const restored = try typed;
            try equal(try restored.status(), (try result).status());
            var buffer: [l.record_size]u8 = undefined;
            try bytes(u8, record, try restored.freeze(&buffer));
            try bytes(u8, &wire, &(try result).freeze());
        };
    };
}

test "§4.6 reject malformed records, crossed slots and impossible assignments" {
    var world = b.Linker.init(std.testing.allocator);
    defer world.deinit();
    var other = b.Linker.init(std.testing.allocator);
    defer other.deinit();
    var image = try b.port(l.Term.xor(), 10);
    const target = try world.open(&image, null);
    const name = target.nominal();
    try fails(error.WrongNominal, other.open(&image, name));
    const hole = target.hole(.first);
    try fails(error.WrongBinder, target.fill(hole, name, complement));
    for (0..identity.len) |n| {
        try fails(error.InvalidRecord, target.fill(hole, name, identity[0..n]));
    }
    for (0..identity.len) |i| {
        var bad = identity.*;
        bad[i] = 2;
        try fails(error.InvalidRecord, target.fill(hole, name, &bad));
    }
    try target.fill(hole, name, identity);
    try fails(error.Duplicate, target.fill(hole, name, identity));
    const saved = target.freeze();
    for (0..saved.len) |n| try fails(error.InvalidRecord, world.restore(&image, saved[0..n], null));
    for (0..saved.len) |i| {
        var bad = saved;
        bad[i] = 255;
        try fails(error.InvalidRecord, world.restore(&image, &bad, null));
    }
    for (0..256) |cell| {
        image[5] = @intCast(cell);
        switch (cell) {
            5, 6, 9, 10 => _ = try world.open(&image, null),
            else => try fails(error.InvalidRecord, world.open(&image, null)),
        }
    }
    var bad = saved;
    bad[27] = 1;
    try fails(error.Incomplete, world.restore(xor_port, &bad, null));
    bad[26] = 1;
    try fails(error.Blocked, world.restore(xor_port, &bad, null));
    try bytes(u8, &saved, &target.freeze());
}

fn linkMany(alloc: std.mem.Allocator, recovered: *bool) !void {
    var world = b.Linker.init(alloc);
    defer world.deinit();
    const original = try world.open(xor_port, null);
    const hole = original.hole(.first);
    const name = original.nominal();
    const saved = original.freeze();
    for (0..32) |_| {
        const peer = world.restore(xor_port, &saved, name) catch |err| {
            try bytes(u8, &saved, &original.freeze());
            try original.fill(hole, name, identity);
            try original.fill(original.hole(.second), name, complement);
            try equal(1, try original.respond(0));
            recovered.* = true;
            return err;
        };
        try peer.fill(peer.hole(.first), original.nominal(), identity);
        try equal(l.Status.missing_both, original.status());
    }
}

test "§4.6 a linker keeps its live instances across allocation failure" {
    var recovered = false;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, linkMany, .{&recovered});
    try std.testing.expect(recovered);
}

test "§2.3 rejecting all three wrong imports preserves the unique completion for XOR" {
    const offer = try b.port(l.Term.xor(), 9);
    for ([_]l.Slot{ .first, .second }) |start| for (0..4) |index| {
        const initial: u2 = @intCast(index);
        const saved = blk: {
            var issuer = b.Linker.init(std.testing.allocator);
            defer issuer.deinit();
            break :blk (try partial(&issuer, &offer, start, initial)).freeze();
        };
        const last: l.Slot = if (start == .first) .second else .first;
        const required = initial ^ 1;
        const menu: u4 = @as(u4, 1) << required;
        const pending: l.Status = switch (last) {
            .first => .{ .missing_first = menu },
            .second => .{ .missing_second = menu },
        };
        var linker = b.Linker.init(std.testing.allocator);
        defer linker.deinit();
        const state = try linker.restore(&offer, &saved, null);
        const hole = state.hole(last);
        const name = state.nominal();
        for (1..4) |delta| {
            try equal(pending, state.status());
            const wrong = writeComponent(last, required ^ @as(u2, @intCast(delta)));
            try fails(error.Blocked, state.fill(hole, name, &wrong));
            try bytes(u8, &saved, &state.freeze());
        }
        try equal(pending, state.status());
        try state.fill(hole, name, &writeComponent(last, required));
        try equal(l.Status.waiting, state.status());
        const armed = state.freeze();
        for ([_]u1{ 0, 1 }) |reply| {
            const trial = try linker.restore(&offer, &armed, null);
            try equal(reply, try trial.respond(reply));
            try equal(reply, trial.status().returned);
        }
    };
}
