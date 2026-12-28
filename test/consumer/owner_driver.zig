const std = @import("std");
const run = @import("run");
const host = @import("host");
const load = @import("table_recover.zig").load;
const equal = std.testing.expectEqual;

const Race = struct {
    entry: usize,
    y: u2,
    edit: usize,
    activation: u32,
    receipts: [2]?u32,
};

fn unchanged(
    session: *host.Session,
    handle: host.Handle,
    request: host.Request,
    expected: host.Result,
) !void {
    const before = try session.checkpoint(handle);
    try equal(expected, try session.submit(handle, request));
    try equal(before, try session.checkpoint(handle));
}

fn transfer(session: *host.Session, handle: host.Handle, revision: u64) !host.Handle {
    const saved = try session.checkpoint(handle);
    try equal(revision, saved.revision);
    const moved = try session.transfer(handle, saved);
    try std.testing.expectError(error.NotOwner, session.view(handle));
    const retry = host.Request{ .action = .{ .reply = 0 } };
    try std.testing.expectError(error.NotOwner, session.submit(handle, retry));
    try std.testing.expectError(error.StaleCheckpoint, session.transfer(moved, saved));
    const current = try session.checkpoint(moved);
    try std.testing.expect(current.generation != saved.generation);
    try equal(saved.revision, current.revision);
    try equal(saved.bytes, current.bytes);
    return moved;
}

fn attempt(live: host.Started, y: u2, edit: usize, r: u1) !?u32 {
    const s = live.session;
    defer s.deinit();
    const atom: u2 = @intCast(edit % 4);
    const mutation = host.Request{
        .action = if (edit < 4) .{ .remove = atom } else .{ .add = atom },
    };
    const h = live.handle;
    try equal(host.Result{ .output = 5, .status = .committed }, try s.submit(h, mutation));
    const activate = host.Request{ .action = .{ .activate = y } };
    const edited = try s.checkpoint(h);
    try equal(1, edited.revision);
    const result = try s.submit(h, activate);
    if (result.status == .rejected) {
        try equal(2, result.output);
        try equal(edited, try s.checkpoint(h));
        try equal(0, (try s.view(h)).sort);
        const blocked = try transfer(s, h, 1);
        try unchanged(s, blocked, activate, result);
        return null;
    }
    try equal(host.Result{ .output = 1, .status = .committed }, result);
    const ack = host.Result{ .output = 1, .status = .replayed };
    const conflict = host.Result{ .output = 3, .status = .rejected };
    const different = host.Request{ .action = .{ .activate = ~y } };
    try unchanged(s, h, activate, ack);
    try unchanged(s, h, different, conflict);
    try equal(1, (try s.view(h)).sort);
    const armed = try transfer(s, h, 2);
    try unchanged(s, armed, activate, ack);
    const reply = host.Request{ .action = .{ .reply = r } };
    const receipt = try s.submit(armed, reply);
    try std.testing.expect(receipt.status == .committed);
    const retry = host.Result{ .output = receipt.output, .status = .replayed };
    try unchanged(s, armed, reply, retry);
    try equal(2, (try s.view(armed)).sort);
    const done = try transfer(s, armed, 3);
    try unchanged(s, done, reply, retry);
    try unchanged(s, done, activate, ack);
    try unchanged(s, done, different, conflict);
    try unchanged(s, done, .{ .action = .{ .reply = ~r } }, conflict);
    return receipt.output;
}

const Receipt = struct { generation: u64, revision: u64, constants: u32 };

fn lookup(plan: anytype, session: *host.Session, permit: ?host.Handle, old: Receipt) !u32 {
    const checkpoint = try session.checkpoint(permit orelse return error.MissingSupport);
    if (old.generation != checkpoint.generation or old.revision != checkpoint.revision)
        return error.StaleInput;
    const cut = try run.restore(plan, &checkpoint.bytes);
    const state = try run.view(plan, cut);
    if (state.sort != 0 or state.view & 9 != old.constants) return error.StaleInput;
    return old.constants | (state.view & 6);
}

const Migration = struct { constants: u32, menu: u32 };

fn migrate(alloc: std.mem.Allocator, plan: anytype, entry: run.Entry) !Migration {
    const live = try host.start(alloc, plan, entry);
    const session = live.session;
    defer session.deinit();
    const saved = try session.checkpoint(live.handle);
    const old = Receipt{
        .generation = saved.generation,
        .revision = saved.revision,
        .constants = (try session.view(live.handle)).view & 9,
    };
    const other = try host.start(alloc, plan, entry);
    defer other.session.deinit();
    const fails = std.testing.expectError;
    try fails(error.MissingSupport, lookup(plan, session, null, old));
    try fails(error.NotOwner, lookup(plan, session, other.handle, old));
    try fails(error.StaleInput, lookup(plan, other.session, other.handle, old));
    const menu = try lookup(plan, session, live.handle, old);
    const moved = try session.transfer(live.handle, saved);
    try fails(error.NotOwner, lookup(plan, session, live.handle, old));
    try fails(error.StaleInput, lookup(plan, session, moved, old));
    var current = old;
    current.generation = (try session.checkpoint(moved)).generation;
    try equal(menu, try lookup(plan, session, moved, current));

    const edit = try session.submit(moved, .{ .action = .{ .add = 1 } });
    try equal(host.Result{ .status = .committed, .output = 5 }, edit);
    try fails(error.StaleInput, lookup(plan, session, moved, current));
    const next = try session.view(moved);
    current.revision += 1;
    current.constants = next.view & 9;
    try equal(next.view, try lookup(plan, session, moved, current));
    return .{ .constants = old.constants, .menu = menu };
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const program = try load(init);
    defer program.plan.deinit();
    if (program.plan.machine().action_count != 18) return error.ExpectedAmendments;
    if (program.entries.len != 64) return error.InvalidDirectory;
    var migrations: [16]Migration = undefined;
    var trials: std.ArrayList(Race) = .empty;
    for (program.entries, 0..) |class, i| {
        const entry = run.Entry{ .identity = program.plan.identity(), .class = class };
        if (i < migrations.len) migrations[i] = try migrate(init.gpa, program.plan, entry);
        const offer = try run.view(program.plan, try run.enter(program.plan, entry));
        for ([_]u2{ 0, 1, 2, 3 }) |y| {
            if ((offer.view >> y) & 1 == 0) continue;
            for (0..8) |edit| {
                var receipts: [2]?u32 = undefined;
                for (&receipts, 0..) |*slot, r| {
                    const live = try host.start(init.gpa, program.plan, entry);
                    slot.* = try attempt(live, y, edit, @intCast(r));
                }
                try trials.append(alloc, .{
                    .entry = i,
                    .y = y,
                    .edit = edit,
                    .activation = if (receipts[0] == null) 2 else 1,
                    .receipts = receipts,
                });
            }
        }
    }
    const json = try std.json.Stringify.valueAlloc(alloc, .{
        .trials = trials.items,
        .migrations = migrations,
    }, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, json);
}
