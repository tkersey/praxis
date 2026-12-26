const std = @import("std");
const praxis = @import("praxis");
const oracle = @import("oracle");
const check = praxis.check;
const host = praxis.host;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Fixture = struct {
    plan: *const check.CheckedPlan,
    entries: [64]u32,

    fn load() !Fixture {
        var product = try praxis.compiler.compile(alloc, praxis.language.Term.xor(), .{ .profile = .amend }, .{});
        defer product.deinit();
        try product.verify();
        var entries: [64]u32 = undefined;
        for (&entries, 0..) |*entry, i| entry.* = try product.entry(@intCast(i / 16), @intCast(i % 16));
        const machine = product.quotient.machine;
        const identity = try check.identity(machine, product.binding);
        const bytes = try check.encode(alloc, machine, product.binding);
        defer alloc.free(bytes);
        return .{ .plan = try check.admit(alloc, bytes, identity, .{}), .entries = entries };
    }
};

fn exercise(session: *host.Session, initial: *const host.Handle, activation: host.Request, receipt: u32) !void {
    var handle = initial;
    const reply = host.Request{ .action = .{ .reply = 1 }, .if_revision = 2 };
    const armed = try session.checkpoint(handle);
    try equal(2, armed.revision);
    try equal(1, (try session.view(handle)).sort);
    for (0..2) |pass| {
        if (pass != 0) {
            handle = try session.transfer(handle, armed);
            try expectError(error.NotOwner, session.submit(initial, reply));
        }
        try equal(host.Result{ .output = 1, .status = .replayed }, try session.submit(handle, activation));
        try equal(host.Result{ .output = 4, .status = .rejected }, try session.submit(handle, .{ .action = .{ .stale = activation.action.activate } }));
    }
    try equal(host.Result{ .output = receipt, .status = .committed }, try session.submit(handle, reply));
    const terminal = try session.checkpoint(handle);
    try equal(3, terminal.revision);
    try equal(2, (try session.view(handle)).sort);
    for (0..2) |pass| {
        if (pass != 0) handle = try session.transfer(handle, terminal);
        try equal(host.Result{ .output = 1, .status = .replayed }, try session.submit(handle, activation));
        try equal(host.Result{ .output = receipt, .status = .replayed }, try session.submit(handle, reply));
        try equal(host.Result{ .output = 3, .status = .rejected }, try session.submit(handle, .{ .action = .{ .reply = 0 }, .if_revision = 2 }));
        try equal(host.Result{ .output = 3, .status = .rejected }, try session.submit(handle, .{ .action = .{ .activate = activation.action.activate ^ 1 } }));
        try equal(3, (try session.checkpoint(handle)).revision);
    }
}

test "the current owner rechecks each of 512 proposed activations and consumes one reply" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    var counts = [3]usize{ 0, 0, 0 };
    for (fixture.entries, 0..) |entry, i| {
        const x: u8 = @intCast(i / 16);
        const allowed: u8 = @intCast(i % 16);
        for ([_]u2{ 0, 1, 2, 3 }) |y| {
            const mask = @as(u8, 1) << y;
            if (oracle.menu(x, allowed) & mask == 0) continue;
            for (0..8) |edit| {
                const live = try host.start(alloc, fixture.plan, entry);
                const s = live.session;
                defer s.deinit();
                const h = live.handle;
                try std.testing.expect((try s.view(h)).view & mask != 0);
                const proposal = host.Request{ .action = .{ .activate = y } };
                const atom: u2 = @intCast(edit % 4);
                const move = if (edit < 4) host.Action{ .remove = atom } else host.Action{ .add = atom };
                const after = oracle.step(.{ .x = x, .allowed = allowed }, oracle.action(@intCast(10 + edit))).state;
                try equal(host.Result{ .output = 5, .status = .committed }, try s.submit(h, .{ .action = move }));
                const edited = try s.checkpoint(h);
                try equal(1, edited.revision);
                const actual = try s.submit(h, proposal);
                if (after.view() & mask == 0) {
                    counts[0] += 1;
                    try equal(host.Result{ .output = 2, .status = .rejected }, actual);
                    try equal(edited, try s.checkpoint(h));
                    _ = try s.submit(h, .{ .action = .{ .add = atom } });
                    try equal(host.Result{ .output = 1, .status = .committed }, try s.submit(h, proposal));
                } else {
                    counts[if (after.allowed == allowed) @as(usize, 2) else 1] += 1;
                    try equal(host.Result{ .output = 1, .status = .committed }, actual);
                    try exercise(s, h, proposal, 9 + oracle.result(x, y, 1));
                }
            }
        }
    }
    try equal([3]usize{ 128, 128, 256 }, counts);
}

test "same bytes do not renew a stale owner or override an exact revision" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    const first = try host.start(alloc, fixture.plan, fixture.entries[15]);
    const s = first.session;
    defer s.deinit();
    const other = try host.start(alloc, fixture.plan, fixture.entries[15]);
    defer other.session.deinit();
    const old = first.handle;
    const before = try s.checkpoint(old);
    const exact = host.Request{ .action = .{ .activate = 1 }, .if_revision = 0 };
    try expectError(error.NotOwner, s.submit(other.handle, exact));
    try expectError(error.StaleCheckpoint, s.transfer(old, try other.session.checkpoint(other.handle)));
    _ = try s.submit(old, .{ .action = .{ .add = 2 } });
    const after = try s.checkpoint(old);
    try equal(before.bytes, after.bytes);
    try expectError(error.StaleCheckpoint, s.transfer(old, before));
    try expectError(error.StaleRevision, s.submit(old, exact));
    var altered = after;
    altered.bytes[0] ^= 1;
    try expectError(error.StaleCheckpoint, s.transfer(old, altered));
    try equal(after, try s.checkpoint(old));
    const fresh = try s.transfer(old, after);
    try expectError(error.StaleCheckpoint, s.transfer(fresh, after));
    try expectError(error.NotOwner, s.transfer(old, after));
    try expectError(error.NotOwner, s.view(old));
    try expectError(error.NotOwner, s.checkpoint(old));
    const current = host.Request{ .action = exact.action, .if_revision = 1 };
    try equal(host.Result{ .output = 1, .status = .committed }, try s.submit(fresh, current));
    try equal(host.Result{ .output = 3, .status = .rejected }, try s.submit(fresh, exact));
    try equal(host.Result{ .output = 1, .status = .replayed }, try s.submit(fresh, current));
    const armed = try praxis.run.restore(fixture.plan, &(try s.checkpoint(fresh)).bytes);
    try expectError(error.NotEntry, host.start(alloc, fixture.plan, armed.class));
}

test "a failed handoff retains the old handle and the original open cut" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    const live = try host.start(failing.allocator(), fixture.plan, fixture.entries[15]);
    const s = live.session;
    defer s.deinit();
    const h = live.handle;
    const old = try s.checkpoint(h);
    failing.fail_index = failing.alloc_index;
    try expectError(error.OutOfMemory, s.transfer(h, old));
    try equal(old, try s.checkpoint(h));
    try equal(host.Result{ .output = 1, .status = .committed }, try s.submit(h, .{ .action = .{ .activate = 1 } }));
}
