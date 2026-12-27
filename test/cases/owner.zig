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
    encoder: praxis.compiler.Encoder,

    fn load() !Fixture {
        var product = try praxis.compiler.compile(
            alloc,
            praxis.language.Term.xor(),
            .{ .profile = .amend },
            .{},
        );
        defer product.deinit();
        const encoder = try product.encoder();
        const machine = product.quotient.machine;
        const bytes = try check.encode(alloc, machine, product.binding);
        defer alloc.free(bytes);
        return .{
            .plan = try check.admit(alloc, bytes, encoder.identity, .{}),
            .encoder = encoder,
        };
    }
};

fn exercise(
    session: *host.Session,
    initial: host.Handle,
    activation: host.Request,
    receipt: u32,
) !void {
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
        try equal(
            host.Result{ .output = 1, .status = .replayed },
            try session.submit(handle, activation),
        );
        const stale = host.Request{ .action = .{ .stale = activation.action.activate } };
        try equal(
            host.Result{ .output = 4, .status = .rejected },
            try session.submit(handle, stale),
        );
    }
    try equal(
        host.Result{ .output = receipt, .status = .committed },
        try session.submit(handle, reply),
    );
    const terminal = try session.checkpoint(handle);
    try equal(3, terminal.revision);
    try equal(2, (try session.view(handle)).sort);
    for (0..2) |pass| {
        if (pass != 0) handle = try session.transfer(handle, terminal);
        try equal(
            host.Result{ .output = 1, .status = .replayed },
            try session.submit(handle, activation),
        );
        try equal(
            host.Result{ .output = receipt, .status = .replayed },
            try session.submit(handle, reply),
        );
        const other_reply = host.Request{ .action = .{ .reply = 0 }, .if_revision = 2 };
        try equal(
            host.Result{ .output = 3, .status = .rejected },
            try session.submit(handle, other_reply),
        );
        const other_act = host.Request{
            .action = .{ .activate = activation.action.activate ^ 1 },
        };
        try equal(
            host.Result{ .output = 3, .status = .rejected },
            try session.submit(handle, other_act),
        );
        try equal(3, (try session.checkpoint(handle)).revision);
    }
}

test "the current owner rechecks each of 512 proposed activations and consumes one reply" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    var counts = [3]usize{ 0, 0, 0 };
    for (0..64) |i| {
        const entry = try fixture.encoder.entry(@intCast(i / 16), @intCast(i % 16));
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
                const move: host.Action = if (edit < 4)
                    .{ .remove = atom }
                else
                    .{ .add = atom };
                const after = oracle.step(
                    .{ .x = x, .allowed = allowed },
                    oracle.action(@intCast(10 + edit)),
                ).state;
                try equal(
                    host.Result{ .output = 5, .status = .committed },
                    try s.submit(h, .{ .action = move }),
                );
                const edited = try s.checkpoint(h);
                try equal(1, edited.revision);
                const actual = try s.submit(h, proposal);
                if (after.view() & mask == 0) {
                    counts[0] += 1;
                    try equal(host.Result{ .output = 2, .status = .rejected }, actual);
                    try equal(edited, try s.checkpoint(h));
                    _ = try s.submit(h, .{ .action = .{ .add = atom } });
                    try equal(
                        host.Result{ .output = 1, .status = .committed },
                        try s.submit(h, proposal),
                    );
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
    const first = try host.start(alloc, fixture.plan, try fixture.encoder.entry(0, 15));
    const s = first.session;
    defer s.deinit();
    const other = try host.start(alloc, fixture.plan, try fixture.encoder.entry(0, 15));
    defer other.session.deinit();
    const old = first.handle;
    const before = try s.checkpoint(old);
    const exact = host.Request{ .action = .{ .activate = 1 }, .if_revision = 0 };
    try expectError(error.NotOwner, s.submit(other.handle, exact));
    try expectError(
        error.StaleCheckpoint,
        s.transfer(old, try other.session.checkpoint(other.handle)),
    );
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
    try expectError(
        error.NotEntry,
        host.start(alloc, fixture.plan, .{ .identity = armed.identity, .class = armed.class }),
    );
}

test "handoff needs no allocation and a failed handoff leaves the current owner in place" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{});
    const live = try host.start(
        failing.allocator(),
        fixture.plan,
        try fixture.encoder.entry(0, 15),
    );
    const s = live.session;
    defer s.deinit();
    const h = live.handle;
    const old = try s.checkpoint(h);
    failing.fail_index = failing.alloc_index;
    var future = old;
    future.generation += 1;
    try expectError(error.StaleCheckpoint, s.transfer(h, future));
    try expectError(error.NotOwner, s.checkpoint(@fromBackingInt(old.generation)));
    try equal(old, try s.checkpoint(h));
    const fresh = try s.transfer(h, old);
    try std.testing.expect(!failing.has_induced_failure);
    try expectError(error.NotOwner, s.checkpoint(h));
    try expectError(error.NotOwner, s.checkpoint(@fromBackingInt(future.generation)));
    try equal(
        host.Result{ .output = 1, .status = .committed },
        try s.submit(fresh, .{ .action = .{ .activate = 1 } }),
    );
}

test "one KiB supports repeated handoffs and storage reuse never revives an old owner" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    const entry = try fixture.encoder.entry(0, 15);
    var buffer: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const first = try host.start(fixed.allocator(), fixture.plan, entry);
    const address = @intFromPtr(first.session);
    const retired = blk: {
        const s = first.session;
        defer s.deinit();
        const used = fixed.end_index;
        var current = first.handle;
        for (0..4096) |_| {
            const old = current;
            current = try s.transfer(old, try s.checkpoint(old));
            try expectError(error.NotOwner, s.view(old));
            try expectError(error.NotOwner, s.checkpoint(first.handle));
        }
        try equal(used, fixed.end_index);
        break :blk current;
    };
    fixed.reset();
    const next = try host.start(fixed.allocator(), fixture.plan, entry);
    defer next.session.deinit();
    try equal(address, @intFromPtr(next.session));
    try expectError(error.NotOwner, next.session.view(first.handle));
    try expectError(error.NotOwner, next.session.view(retired));
    _ = try next.session.view(next.handle);
}

test "fixed workspace returns from a session to its plan and the caller" {
    const fixture = try Fixture.load();
    defer fixture.plan.deinit();
    const entry = try fixture.encoder.entry(0, 15);
    const bytes = try check.encode(alloc, fixture.plan.machine(), entry.identity.binding);
    defer alloc.free(bytes);
    var storage: [16000]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    for (0..8) |prefix| {
        const keep = try region.allocator().alloc(u8, prefix);
        defer region.allocator().free(keep);
        for (0..2) |_| {
            const plan = try check.admit(region.allocator(), bytes, entry.identity, .{});
            const end = region.end_index;
            const first = try host.start(region.allocator(), plan, entry);
            const second = try host.start(region.allocator(), plan, entry);
            second.session.deinit();
            _ = try first.session.view(first.handle);
            first.session.deinit();
            try equal(end, region.end_index);
            plan.deinit();
            try equal(prefix, region.end_index);
        }
    }
}
