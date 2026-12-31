const std = @import("std");
const p = @import("praxis");
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const host = p.host.context;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;
const expect = std.testing.expect;
const alloc = std.testing.allocator;

fn checkUse(open: host.Started, reissue: bool) !host.Receipt {
    const session = open.session;
    const handle = open.handle;
    const old = open.receipt;
    try reject(error.Finished, session.reobserve(handle, old, 1));
    const after = if (reissue) try session.reobserve(handle, old, 0) else old;
    try equal(old.terminal.bytes(), after.terminal.bytes());
    try equal(old.issuer, after.issuer);
    try equal(@as(u64, @intFromBool(reissue)), after.generation);
    if (reissue) {
        try reject(error.StaleReceipt, session.reobserve(handle, old, 0));
        try reject(error.StaleReceipt, session.observe(handle, old));
    } else {
        try equal(old.terminal, try session.observe(handle, old));
    }
    var forged = after;
    forged.terminal.answer = !forged.terminal.answer;
    try reject(error.StaleReceipt, session.observe(handle, forged));
    forged = after;
    forged.terminal.program.binding[0] ^= 1;
    try reject(error.StaleReceipt, session.observe(handle, forged));
    forged = after;
    forged.terminal.program.digest[0] ^= 1;
    try reject(error.StaleReceipt, session.observe(handle, forged));
    try equal(old.terminal, try session.observe(handle, after));
    const latest = try session.reobserve(handle, after, 0);
    try equal(after.generation + 1, latest.generation);
    try equal(old.terminal, try session.observe(handle, latest));
    return latest;
}

test "E2 a terminal answer survives renewal but the old receipt does not" {
    const program = try Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{}, .{ .promise = "bit", .observations = "answer", .rules = "", .dependencies = "" }, 4096);
    defer program.deinit();
    var a: host.Resident = .{};
    var b: host.Resident = .{};
    var before: ?struct { open: host.Started, latest: host.Receipt } = null;
    for ([_]bool{ false, true }) |answer| {
        const dialog = try Dialog.start(alloc, program, answer, &.{}, .{});
        defer dialog.deinit();
        try reject(error.Unfinished, dialog.terminal());
        try reject(error.Unfinished, a.openTerminal(dialog));
        if (before) |prior| {
            try equal(
                prior.latest.terminal,
                try prior.open.session.observe(prior.open.handle, prior.latest),
            );
        }
        var fuel: usize = 1;
        try equal(Dialog.Progress{ .returned = answer }, try dialog.pump(&fuel));
        try equal(0, fuel);
        const first = try a.openTerminal(dialog);
        const second = try b.openTerminal(dialog);
        if (before) |prior| {
            try reject(
                error.NotOwner,
                first.session.observe(prior.open.handle, prior.latest),
            );
        }
        try equal(answer, first.receipt.terminal.answer);
        try equal(first.receipt.terminal.bytes(), second.receipt.terminal.bytes());
        try expect(first.receipt.issuer != second.receipt.issuer);
        try reject(error.NotOwner, first.session.observe(second.handle, first.receipt));
        try reject(error.StaleReceipt, first.session.observe(first.handle, second.receipt));
        const t0 = try checkUse(first, false);
        const t1 = try checkUse(second, true);
        try equal(t0.terminal.bytes(), t1.terminal.bytes());
        try expect(t0.generation != t1.generation);
        before = .{ .open = first, .latest = t0 };
    }
}

test "E2 terminal resident requires an issued runtime image" {
    const admitted = try Checked.admit(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{});
    defer admitted.deinit();
    const dialog = try Dialog.start(alloc, admitted, true, &.{}, .{});
    defer dialog.deinit();
    try reject(error.Unfinished, dialog.terminal());
    var fuel: usize = 1;
    try equal(Dialog.Progress{ .returned = true }, try dialog.pump(&fuel));
    try reject(error.NoRuntime, dialog.terminal());
    var resident: host.Resident = .{};
    try reject(error.NoRuntime, resident.openTerminal(dialog));
}

test "E2 nested child dialogs cannot mint root terminals or resident receipts" {
    const program = try Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .nested = 1 } },
                .{ .negate = 1 },
            }, .result = 2 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{}, .{
        .promise = "nested",
        .observations = "root",
        .rules = "",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    const names = [_]Dialog.Name{@splat('n')};
    const parent = try Dialog.start(alloc, program, true, &names, .{});
    defer parent.deinit();
    var fuel: usize = 8;
    const req = (try parent.pump(&fuel)).request;
    const child = try parent.beginNested(req, alloc, .{});
    defer child.deinit();
    var resident: host.Resident = .{};
    try reject(error.ParentRequired, child.terminal());
    try reject(error.ParentRequired, resident.openTerminal(child));
    try equal(Dialog.Progress{ .returned = true }, try child.pump(&fuel));
    try reject(error.ParentRequired, child.terminal());
    try reject(error.ParentRequired, resident.openTerminal(child));
    try expect(try parent.join(req, child, &fuel));
    try equal(Dialog.Progress{ .returned = false }, try parent.pump(&fuel));
    const opened = try resident.openTerminal(parent);
    try equal(false, (try opened.session.observe(opened.handle, opened.receipt)).answer);
}

test "E2 inspecting a token separates every renewal of one terminal" {
    const program = try Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{}, .{ .promise = "bit", .observations = "answer", .rules = "", .dependencies = "" }, 4096);
    defer program.deinit();
    const dialog = try Dialog.start(alloc, program, true, &.{}, .{});
    defer dialog.deinit();
    var fuel: usize = 1;
    try equal(Dialog.Progress{ .returned = true }, try dialog.pump(&fuel));
    const answers = try terminalClasses(dialog, .answer);
    const tokens = try terminalClasses(dialog, .answer_and_token);
    try equal(1, answers);
    try equal(32, tokens);
    try equal(0, std.math.log2_int_ceil(usize, answers));
    try equal(5, std.math.log2_int_ceil(usize, tokens));
}

const OwnerPromise = enum { answer, answer_and_token };

fn terminalClasses(dialog: *Dialog, comptime promise: OwnerPromise) !usize {
    const cut = try dialog.terminal();
    var resident: host.Resident = .{};
    const start = try resident.openTerminal(dialog);
    const owner = start.session;
    const h = start.handle;
    const Observation = switch (promise) {
        .answer => bool,
        .answer_and_token => struct {
            answer: bool,
            issuer: @TypeOf(start.receipt.issuer),
            generation: @TypeOf(start.receipt.generation),
        },
    };
    var history: [32]host.Receipt = undefined;
    var seen: [history.len]Observation = undefined;
    var classes: usize = 0;
    for (&history, 0..) |*current, i| {
        current.* = if (i == 0) start.receipt else try owner.reobserve(h, history[i - 1], 0);
        const terminal = try owner.observe(h, current.*);
        try equal(cut.bytes(), terminal.bytes());
        try equal(cut, current.terminal);
        try equal(start.receipt.issuer, current.issuer);
        try equal(i, current.generation);
        const observation: Observation = switch (promise) {
            .answer => terminal.answer,
            .answer_and_token => .{
                .answer = terminal.answer,
                .issuer = current.issuer,
                .generation = current.generation,
            },
        };
        for (seen[0..classes]) |prior| {
            if (std.meta.eql(prior, observation)) break;
        } else {
            seen[classes] = observation;
            classes += 1;
        }
        // Each prior receipt succeeded at its own cut and separates it from this one.
        for (history[0..i]) |previous| {
            try reject(error.StaleReceipt, owner.observe(h, previous));
        }
        try equal(terminal, try owner.observe(h, current.*));
        try equal(terminal, try dialog.terminal());
    }
    // With the issuer fixed, both promises still require these owner distinctions.
    const owner_bits = std.math.log2_int_ceil(usize, history.len);
    const generation_bits = @bitSizeOf(@TypeOf(start.receipt.generation));
    try equal(5, owner_bits);
    try expect(generation_bits >= owner_bits);
    try equal(64, generation_bits);
    try equal(128, generation_bits + @bitSizeOf(@TypeOf(start.receipt.issuer)));
    return classes;
}

const bindings = [_]Dialog.Name{ @splat(11), @splat(22) };
const cap = p.run.context.Capacity{ .frames = 1, .values = 4, .closures = 0, .cells = 0 };

fn issueRequests() !*const Checked {
    return Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .replies = &.{ .bit, .bit },
        .blocks = &.{.{ .signature = 0, .body = &.{
            .{ .request = .{ .site = 0, .payload = 0 } },
            .{ .request = .{ .site = 1, .payload = 1 } },
            .{ .xor_bits = .{ 1, 2 } },
        }, .result = 3 }},
    }, .{}, .{
        .promise = "two sends",
        .observations = "xor",
        .rules = "",
        .dependencies = "",
    }, 512);
}

const Provider = struct {
    sends: usize = 0,
    jobs: [2]host.Attempt = undefined,

    fn deliver(self: *Provider, live: host.Opened, offered: host.View, raw: u8) !host.Application {
        const s = live.session;
        const h = live.handle;
        const job = try s.dispatch(h, offered.ticket);
        try equal(bindings[self.sends], job.request.name);
        for (self.jobs[0..self.sends]) |old| {
            try expect(old.request.occurrence != job.request.occurrence);
        }
        self.jobs[self.sends] = job;
        self.sends += 1;
        var fuel: usize = 16;
        const possible = try s.view(h);
        try equal(.possible, possible.ticket.phase);
        try reject(error.StaleTicket, s.dispatch(h, offered.ticket));
        try reject(error.NotOffered, s.dispatch(h, possible.ticket));
        try reject(error.Unsettled, s.transfer(h, possible.ticket));
        try reject(error.Unsettled, s.close(h));
        try reject(error.NoCapture, s.apply(h, job, &fuel));
        try equal(16, fuel);
        var other = job;
        other.request.payload = !other.request.payload;
        try reject(error.WrongAttempt, s.capture(h, other, raw));
        try equal(possible, try s.view(h));
        try s.capture(h, job, raw);
        const acquired = try s.view(h);
        try equal(.acquired, acquired.ticket.phase);
        try s.capture(h, job, raw);
        try reject(error.Conflict, s.capture(h, job, raw ^ 1));
        try reject(error.Unsettled, s.transfer(h, acquired.ticket));
        try reject(error.Unsettled, s.close(h));
        try reject(error.NotOffered, s.dispatch(h, acquired.ticket));
        fuel = 0;
        try reject(error.Exhausted, s.apply(h, job, &fuel));
        try equal(acquired, try s.view(h));
        fuel = 1;
        try reject(error.Exhausted, s.apply(h, job, &fuel));
        try equal(0, fuel);
        const projected = try s.view(h);
        try equal(.projected, projected.ticket.phase);
        try equal(acquired.ticket.epoch + 1, projected.ticket.epoch);
        try equal(acquired.ticket.revision, projected.ticket.revision);
        try reject(error.StaleTicket, s.transfer(h, acquired.ticket));
        try reject(error.Unsettled, s.transfer(h, projected.ticket));
        try reject(error.Unsettled, s.close(h));
        try s.capture(h, job, raw);
        try reject(error.Conflict, s.capture(h, job, raw ^ 1));
        try reject(error.Exhausted, s.apply(h, job, &fuel));
        try equal(projected, try s.view(h));
        fuel = 1;
        const result = try s.apply(h, job, &fuel);
        try equal(0, fuel);
        try equal(.applied, result.receipt.disposition);
        try equal(raw, result.receipt.raw);
        try expect(!result.replayed);
        try verifyReplay(live, result);
        try reject(error.Conflict, s.apply(h, other, &fuel));
        return result;
    }
};

fn verifyReplay(live: host.Opened, result: host.Application) !void {
    const s = live.session;
    const h = live.handle;
    const receipt = result.receipt;
    try equal(receipt.attempt.offer.revision + 1, receipt.revision);
    const before = try s.view(h);
    var none: usize = 0;
    try s.capture(h, receipt.attempt, receipt.raw);
    const replay = try s.apply(h, receipt.attempt, &none);
    try equal(receipt, replay.receipt);
    try expect(replay.replayed);
    try equal(before, try s.view(h));
    try reject(error.Conflict, s.capture(h, receipt.attempt, receipt.raw ^ 1));
}

fn advance(live: host.Opened, tick: usize) !host.View {
    const s = live.session;
    const h = live.handle;
    var v = try s.view(h);
    for (0..3) |_| {
        var fuel: usize = 0;
        try equal(v, try s.pump(h, v.ticket, &fuel));
        try reject(error.Unsettled, s.transfer(h, v.ticket));
        fuel = tick;
        const after = try s.pump(h, v.ticket, &fuel);
        try equal(v.ticket.epoch + tick - fuel, after.ticket.epoch);
        try reject(error.StaleTicket, s.pump(h, v.ticket, &fuel));
        if (after.ticket.phase != .private) return after;
        try equal(v.ticket.revision, after.ticket.revision);
        v = after;
    }
    return error.Stalled;
}

fn runTwo(resident: *host.Resident, program: *const Checked, bits: usize) !host.Opened {
    const input = bits & 1 != 0;
    var live = try resident.openDialog(alloc, program, input, &bindings, cap);
    const session = live.session;
    const h = live.handle;
    const tick = 1 + (bits >> 4);
    const a: u8 = @intCast((bits >> 1) & 1);
    const b: u8 = @intCast((bits >> 2) & 1);
    const first = try advance(live, tick);
    try equal(input, first.event.request.payload);
    var provider = Provider{};
    const one = try provider.deliver(live, first, a);
    const second = try advance(live, tick);
    try equal(a == 1, second.event.request.payload);
    try equal(3, second.ticket.revision);
    try reject(error.Busy, resident.openDialog(alloc, program, true, &bindings, cap));
    try reject(error.StaleTicket, session.transfer(h, first.ticket));
    if (bits & 8 != 0) {
        live = try session.transfer(h, second.ticket);
        try reject(error.NotOwner, session.dispatch(h, second.ticket));
        try reject(error.NotOwner, session.capture(h, one.receipt.attempt, a));
        try reject(error.StaleTicket, session.dispatch(live.handle, second.ticket));
    }
    try verifyReplay(live, one);
    const two = try provider.deliver(live, try session.view(live.handle), b);
    const done = try advance(live, tick);
    try equal(a != b, done.event.returned);
    try equal(5, done.ticket.revision);
    try equal(8, done.ticket.epoch);
    if (bits & 8 != 0) {
        try equal(live.view, try session.transferReceipt(live.handle, second.ticket));
        try equal(done, try session.view(live.handle));
    }
    const moved = try session.transfer(live.handle, done.ticket);
    try reject(error.NotOwner, session.transferReceipt(live.handle, done.ticket));
    try equal(moved.view, try session.transferReceipt(moved.handle, done.ticket));
    try reject(error.StaleTicket, session.transferReceipt(moved.handle, second.ticket));
    try verifyReplay(moved, two);
    var fuel: usize = 4;
    try reject(error.NotOwner, session.apply(live.handle, two.receipt.attempt, &fuel));
    try reject(error.Expired, session.apply(moved.handle, one.receipt.attempt, &fuel));
    try equal(4, fuel);
    try equal(2, provider.sends);
    return moved;
}

test "§12 each accepted reply is applied once across projection stops and changed owners" {
    const program = try issueRequests();
    defer program.deinit();
    var resident = host.Resident{};
    var previous: ?host.Opened = null;
    for (0..64) |bits| {
        const final = try runTwo(&resident, program, bits);
        if (previous) |old| try reject(error.NotOwner, old.session.view(old.handle));
        try final.session.close(final.handle);
        try reject(error.NotOwner, final.session.view(final.handle));
        previous = final;
    }
}

test "§12 a rejected projection retains the captured byte with its exact attempt" {
    const program = try issueRequests();
    defer program.deinit();
    var resident = host.Resident{};
    const live = try resident.openDialog(alloc, program, true, &bindings, cap);
    const s = live.session;
    const h = live.handle;
    const offered = try advance(live, 1);
    const job = try s.dispatch(h, offered.ticket);
    try s.capture(h, job, 255);
    var fuel: usize = 1;
    const rejection = try s.apply(h, job, &fuel);
    try equal(.rejected, rejection.receipt.disposition);
    try equal(255, rejection.receipt.raw);
    try verifyReplay(live, rejection);
    try equal(.failed, (try s.view(h)).ticket.phase);
    try s.close(h);
}

const Race = struct {
    live: host.Opened,
    offered: host.View,
    start: std.atomic.Value(bool) = .init(false),
    outputs: [2]?host.Attempt = @splat(null),
    unexpected: [2]bool = @splat(false),

    fn compete(self: *Race, index: usize) void {
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
        self.outputs[index] = self.live.session.dispatch(
            self.live.handle,
            self.offered.ticket,
        ) catch |err| switch (err) {
            error.Busy, error.StaleTicket => return,
            else => {
                self.unexpected[index] = true;
                return;
            },
        };
    }
};

test "§12 two competing dispatchers can receive only one attempt" {
    const program = try issueRequests();
    defer program.deinit();
    for (0..32) |case| {
        var resident = host.Resident{};
        const live = try resident.openDialog(alloc, program, true, &bindings, cap);
        const s = live.session;
        const h = live.handle;
        var race = Race{ .live = live, .offered = try advance(live, 1) };
        const first = case % 2;
        if (@import("builtin").single_threaded) {
            race.start.store(true, .release);
            race.compete(first);
            race.compete(first ^ 1);
            try expect(race.outputs[first] != null);
        } else {
            const another = try std.Thread.spawn(.{}, Race.compete, .{ &race, first });
            race.start.store(true, .release);
            race.compete(first ^ 1);
            another.join();
        }
        try equal([2]bool{ false, false }, race.unexpected);
        const a, const b = race.outputs;
        try expect((a != null) != (b != null));
        const winner = a orelse b.?;
        try s.capture(h, winner, 1);
        var fuel: usize = 2;
        try verifyReplay(live, try s.apply(h, winner, &fuel));
        try s.close(h);
    }
}

fn useResident(a: std.mem.Allocator, program: *const Checked) !void {
    var resident = host.Resident{};
    const live = try resident.openDialog(a, program, false, &bindings, cap);
    const offered = try advance(live, 1);
    var provider = Provider{};
    _ = try provider.deliver(live, offered, 0);
    try live.session.close(live.handle);
}

test "§12 reserve before a send and perform no allocations to capture, apply or replay" {
    const program = try issueRequests();
    defer program.deinit();
    try std.testing.checkAllAllocationFailures(alloc, useResident, .{program});
    var buf: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    fixed.end_index = 5;
    var resident = host.Resident{};
    const live = try resident.openDialog(fixed.allocator(), program, false, &bindings, cap);
    fixed.buffer.len = fixed.end_index;
    const offered = try advance(live, 1);
    var provider = Provider{};
    _ = try provider.deliver(live, offered, 1);
    try live.session.close(live.handle);
    try equal(5, fixed.end_index);
}

const Reentry = struct {
    slot: *host.Resident,
    terminal: *const Dialog,
    old: host.Started,
    program: *const Checked,
    fail: bool = true,
    calls: usize = 0,
    failure: ?anyerror = null,

    fn allocator(self: *Reentry) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = obtain,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn probe(self: *Reentry) !void {
        self.calls += 1;
        try expect(self.slot.mutex.tryLock());
        self.slot.mutex.unlock();
        const s = self.old.session;
        const h = self.old.handle;
        try reject(error.Busy, self.slot.openTerminal(self.terminal));
        try reject(error.Busy, self.slot.openDialog(alloc, self.program, true, &bindings, cap));
        try reject(error.Busy, s.observe(h, self.old.receipt));
        try reject(error.Busy, s.reobserve(h, self.old.receipt, 0));
        try reject(error.Busy, s.view(h));
        try reject(error.Busy, s.close(h));
    }

    fn obtain(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Reentry = @ptrCast(@alignCast(ctx));
        self.probe() catch |err| {
            self.failure = err;
        };
        if (self.fail) return null;
        return alloc.rawAlloc(len, alignment, ra);
    }

    fn release(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Reentry = @ptrCast(@alignCast(ctx));
        self.probe() catch |err| {
            self.failure = err;
        };
        alloc.rawFree(bytes, alignment, ra);
    }
};

test "§12 allocator reentry cannot replace, observe or close a resident during open or release" {
    const program = try issueRequests();
    defer program.deinit();
    const guest = try Dialog.startLinear(alloc, program, true, &bindings, cap);
    defer guest.deinit();
    var fuel: usize = 6;
    for ([_]bool{ false, true }) |bit| {
        const request = (try guest.pump(&fuel)).request;
        try expect(try guest.reply(request, bit, &fuel));
    }
    try equal(Dialog.Progress{ .returned = true }, try guest.pump(&fuel));
    var slot = host.Resident{};
    const old = try slot.openTerminal(guest);
    const s = old.session;
    var hook = Reentry{ .slot = &slot, .terminal = guest, .old = old, .program = program };
    const a = hook.allocator();
    try reject(error.NoSpace, slot.openDialog(a, program, true, &bindings, .{ .frames = 0 }));
    try equal(0, hook.calls);
    try reject(error.OutOfMemory, slot.openDialog(a, program, true, &bindings, cap));
    try equal(1, hook.calls);
    try equal(old.receipt.terminal, try s.observe(old.handle, old.receipt));
    try reject(error.Finished, s.view(old.handle));
    hook.fail = false;
    const live = try slot.openDialog(a, program, false, &bindings, cap);
    try equal(s, live.session);
    try reject(error.NotOwner, s.observe(old.handle, old.receipt));
    try reject(error.NotOwner, s.reobserve(old.handle, old.receipt, 0));
    try reject(error.StaleReceipt, s.observe(live.handle, old.receipt));
    try reject(error.StaleReceipt, s.reobserve(live.handle, old.receipt, 0));
    try equal(live.view, try s.view(live.handle));
    try reject(error.Busy, slot.openTerminal(guest));
    const offered = try advance(live, 1);
    const job = try s.dispatch(live.handle, offered.ticket);
    try reject(error.Busy, slot.openTerminal(guest));
    try reject(error.Busy, slot.openDialog(a, program, true, &bindings, cap));
    try s.capture(live.handle, job, 0);
    fuel = 2;
    _ = try s.apply(live.handle, job, &fuel);
    try s.close(live.handle);
    try equal(3, hook.calls);
    if (hook.failure) |err| return err;
    const renewed = try slot.openTerminal(guest);
    try reject(error.NotOwner, s.close(live.handle));
    try reject(error.NotOwner, s.observe(old.handle, old.receipt));
    try equal(old.receipt.terminal, try s.observe(renewed.handle, renewed.receipt));
}

test "§12 matching runtime and guest progress neither cross subjects nor authorize a new send" {
    const program = try issueRequests();
    defer program.deinit();
    var slots = [2]host.Resident{ .{}, .{} };
    const left = try slots[0].openDialog(alloc, program, true, &bindings, cap);
    const right = try slots[1].openDialog(alloc, program, true, &bindings, cap);
    const a = try advance(left, 1);
    const b = try advance(right, 1);
    const s = left.session;
    const h = left.handle;
    try equal(a.ticket.runtime, b.ticket.runtime);
    try expect(a.ticket.subject != b.ticket.subject);
    try reject(error.NotOwner, s.dispatch(right.handle, a.ticket));
    inline for (@typeInfo(host.Ticket).@"struct".field_names) |field| {
        var stale = a.ticket;
        if (comptime std.mem.eql(u8, field, "runtime")) {
            stale.runtime.digest[0] ^= 1;
        } else if (comptime std.mem.eql(u8, field, "owner") or
            std.mem.eql(u8, field, "subject"))
        {
            @field(stale, field) = @field(b.ticket, field);
        } else @field(stale, field) = @field(left.view.ticket, field);
        try reject(error.StaleTicket, s.dispatch(h, stale));
        try reject(error.StaleTicket, s.transfer(h, stale));
        try equal(a, try s.view(h));
    }
    const job = try s.dispatch(h, a.ticket);
    const other = try right.session.dispatch(right.handle, b.ticket);
    var crossed = job;
    crossed.request = other.request;
    try reject(error.WrongAttempt, s.capture(h, crossed, 1));
    crossed = .{ .offer = other.offer, .request = job.request };
    try reject(error.WrongAttempt, s.capture(h, crossed, 1));
    var fuel: usize = 4;
    try reject(error.WrongAttempt, s.apply(h, other, &fuel));
    try equal(4, fuel);
    try s.capture(h, job, 1);
    try right.session.capture(right.handle, other, 0);
    try equal(1, (try s.apply(h, job, &fuel)).receipt.raw);
    try equal(0, (try right.session.apply(right.handle, other, &fuel)).receipt.raw);
    try equal(0, fuel);
    try s.close(h);
    try right.session.close(right.handle);
}

test "§12 a guest fault retains the applied occurrence and refuses fresh work" {
    const program = try Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .operations = 1,
        .blocks = &.{.{ .signature = 0, .body = &.{
            .{ .request = .{ .site = 0, .payload = 0 } },
            .{ .require_true = 1 },
        }, .result = 1 }},
    }, .{}, .{ .promise = "assert", .observations = "bit", .rules = "", .dependencies = "" }, 512);
    defer program.deinit();
    var resident = host.Resident{};
    const live = try resident.openDialog(alloc, program, true, bindings[0..1], cap);
    const s = live.session;
    const h = live.handle;
    var provider = Provider{};
    const applied = try provider.deliver(live, try advance(live, 1), 0);
    const before = try s.view(h);
    var fuel: usize = 2;
    try reject(error.RequirementFailed, s.pump(h, before.ticket, &fuel));
    const after = try s.view(h);
    try equal(.failed, after.ticket.phase);
    try equal(before.ticket.epoch + 1, after.ticket.epoch);
    try reject(error.StaleTicket, s.pump(h, before.ticket, &fuel));
    try reject(error.NotPrivate, s.pump(h, after.ticket, &fuel));
    try reject(error.NotOffered, s.dispatch(h, after.ticket));
    try equal(1, fuel);
    try verifyReplay(live, applied);
    try s.close(h);
}

const LocalPhase = @FieldType(host.Ticket, "phase");
const valid = [_]LocalPhase{
    .private, .offered, .possible, .acquired, .projected,
    .private, .offered, .possible, .acquired, .projected,
    .private, .private, .returned,
};
const invalid = valid[0..9].* ++ [_]LocalPhase{.failed};
const epoch = [_]u64{ 0, 1, 1, 1, 2, 3, 4, 4, 4, 5, 6, 7, 8 };
const revision = [_]u64{ 0, 1, 1, 1, 1, 2, 3, 3, 3, 3, 4, 4, 5 };

fn attemptClose(live: host.Opened, current: host.View) !bool {
    const s = live.session;
    const h = live.handle;
    switch (current.ticket.phase) {
        .possible, .acquired, .projected => {
            try reject(error.Unsettled, s.close(h));
            try equal(current, try s.view(h));
            return false;
        },
        else => {
            try s.close(h);
            try reject(error.NotOwner, s.close(h));
            return true;
        },
    }
}

fn runToClose(program: *const Checked, raw: u8, stop: usize) !void {
    const trace: []const LocalPhase = if (raw <= 1) &valid else &invalid;
    var resident = host.Resident{};
    const live = try resident.openDialog(alloc, program, true, &bindings, cap);
    const s = live.session;
    const h = live.handle;
    var attempt: host.Attempt = undefined;
    var first: host.Application = undefined;
    var sends: usize = 0;
    for (trace, 0..) |phase, index| {
        const current = try s.view(h);
        const ticket = current.ticket;
        try equal(phase, ticket.phase);
        try equal(epoch[index], ticket.epoch);
        try equal(if (phase == .failed) 4 else revision[index], ticket.revision);
        if (index >= 5 and ticket.revision < 4) try verifyReplay(live, first);
        if (index >= stop and try attemptClose(live, current)) return;
        var fuel: usize = 1;
        switch (phase) {
            .private => _ = try s.pump(h, ticket, &fuel),
            .offered => {
                attempt = try s.dispatch(h, ticket);
                try equal(bindings[sends], attempt.request.name);
                sends += 1;
            },
            .possible => try s.capture(h, attempt, if (sends == 1) 1 else raw),
            .acquired, .projected => {
                if (phase == .acquired and (sends == 1 or raw <= 1)) {
                    try reject(error.Exhausted, s.apply(h, attempt, &fuel));
                } else {
                    const applied = try s.apply(h, attempt, &fuel);
                    try expect(!applied.replayed);
                    try equal(if (sends == 1) 1 else raw, applied.receipt.raw);
                    try equal(sends == 2 and raw > 1, applied.receipt.disposition == .rejected);
                    if (sends == 1) first = applied;
                    try verifyReplay(live, applied);
                }
            },
            .failed, .returned => unreachable,
        }
        try equal(@as(usize, @intFromBool(phase == .possible or phase == .offered)), fuel);
    }
    return error.DidNotClose;
}

test "§6 and §12 every close point preserves custody until the matching settlement" {
    const program = try issueRequests();
    defer program.deinit();
    for (0..256) |raw| {
        const trace: []const LocalPhase = if (raw <= 1) &valid else &invalid;
        for (0..trace.len) |stop| {
            errdefer std.debug.print("v1 raw={d} close={d} {any}\n", .{ raw, stop, trace });
            try runToClose(program, @intCast(raw), stop);
        }
    }
}

test "§12 refuse an unissued runtime, nested request, observation or nonbit reply before opening" {
    const d = p.data.context.calls;
    const sources = [_]d.Program{
        .{
            .operations = 1,
            .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
            .blocks = &.{
                .{ .signature = 0, .body = &.{
                    .{ .request = .{ .site = 0, .payload = 0, .nested = 1 } },
                }, .result = 1 },
                .{ .signature = 0, .body = &.{}, .result = 0 },
            },
        },
        .{
            .operations = 1,
            .signatures = &.{.{ .input = .bit, .output = .bit }},
            .products = &.{.{ .left = .bit, .right = .bit }},
            .blocks = &.{.{ .signature = 0, .body = &.{
                .{ .pair = .{ .product = 0, .left = 0, .right = 0 } },
                .{ .observe = 1 },
            }, .result = 0 }},
        },
        .{
            .replies = &.{.byte},
            .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
            .blocks = &.{.{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0 } },
            }, .result = 0 }},
        },
    };
    var slot = host.Resident{};
    for (sources) |source| {
        const plain = try Checked.admit(alloc, source, .{});
        defer plain.deinit();
        const issued = try Checked.issueRuntime(alloc, source, .{}, .{
            .promise = "admission",
            .observations = "bit",
            .rules = "",
            .dependencies = "",
        }, 512);
        defer issued.deinit();
        var none = std.heap.FixedBufferAllocator.init(&.{});
        const a = none.allocator();
        try reject(error.NoRuntime, slot.openDialog(a, plain, true, bindings[0..1], cap));
        try reject(error.Unsupported, slot.openDialog(a, issued, true, bindings[0..1], cap));
    }
    const program = try issueRequests();
    defer program.deinit();
    const live = try slot.openDialog(alloc, program, true, &bindings, cap);
    try live.session.close(live.handle);
}
