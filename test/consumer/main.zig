const p = @import("praxis");
const d = @import("praxis_data");

test "portable modules share one data vocabulary" {
    const m = p.data.Machine{
        .states = &.{.{ .sort = 0, .view = 17 }},
        .action_count = 1,
        .edges = &.{.{ .target = 0, .output = 2 }},
    };
    const e: d.Edge = try m.transition(0, 0);
    if (e.target != 0 or e.output != 2) return error.UnexpectedEdge;
}

const std = @import("std");
const l = p.language;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;
const identity = l.Converter{ .values = .{ 0, 1 } };
const complement = l.Converter{ .values = .{ 1, 0 } };

test "an ordinary guest caller needs no encoding errors" {
    const Errors = error{
        InvalidCapture,
        InvalidEntry,
        InvalidImports,
        InvalidNested,
        InvalidProduct,
        InvalidSignature,
        InvalidSite,
        InvalidSlot,
        InvalidTarget,
        OneShot,
        OutOfMemory,
        TooLarge,
        UndeclaredEffect,
        WrongSort,
    };
    const Program = p.check.context.CheckedProgram;
    const result: Errors!*const Program = Program.admit(std.testing.allocator, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{});
    const program = try result;
    defer program.deinit();
    try equal(null, program.binding());
    try equal(null, program.runtime());
}

test "an independent author fills either slot across a checkpoint" {
    const open = try l.Residual.enter(l.Term.xor(), 10);
    try equal(l.Status.missing_both, try open.status());
    const partial = try open.bind(.first, identity);
    try equal(4, (try partial.status()).missing_second);
    try fails(error.Incomplete, partial.respond(0));
    try fails(error.Blocked, partial.bind(.second, identity));
    var buf: [l.record_size]u8 = undefined;
    const saved = try partial.freeze(&buf);
    try std.testing.expectEqualSlices(u8, "PXB1\x0a\x01\x04\x02\x05\x01\x04\x01\x05\x07", saved);
    const restored = try l.Residual.restore(saved);
    const armed = try restored.bind(.second, complement);
    try equal(l.Status.waiting, try armed.status());
    const reverse = try open.bind(.second, complement);
    try equal(2, (try reverse.status()).missing_first);
    try equal(armed, try reverse.bind(.first, identity));
    const done = try armed.respond(1);
    try equal(1, (try done.status()).returned);
    try equal(done, try done.respond(1));
    try fails(error.Conflict, done.respond(0));
    for (0..saved.len) |n| try fails(error.InvalidRecord, l.Residual.restore(saved[0..n]));
    buf[7] = 1;
    try fails(error.Incomplete, l.Residual.restore(saved));
    buf[8] = 255;
    try fails(error.InvalidRecord, l.Residual.restore(saved));
}

test "sharing a converter cannot recover an erased input unless the observer restores it" {
    const erased = try l.Term.init(&.{ .zero, .first });
    const restored = try l.Term.init(&.{ .zero, .first, .reply, .xor_bits });
    try equal(0, (try p.law.derive(erased)).bindSecond(0, 9));
    try equal(3, (try p.law.derive(restored)).bindSecond(0, 9));
    const diagonal = try l.Term.init(&.{ .reply, .first, .reply, .first, .xor_bits });
    try equal(0, (try p.law.derive(diagonal)).bindSecond(0, 9));
    try fails(error.InvalidTerm, l.Term.init(&.{.first}));
    try fails(error.InvalidTerm, l.Term.init(&.{ .zero, .one }));
}

test "§9.7 keeping both alternatives loses a later nested observation" {
    const Domain = p.factor.Restricted(2);
    var rows: [2]u64 = undefined;
    const first: u64 = 1;
    for ([_]u64{ 1, 3 }, &rows) |second, *row| {
        const total = first + second;
        const first_callback = first - 1;
        const last = first_callback + second;
        const old = first | ((total % 2) << 1) | ((total % 2) << 2) | (first_callback << 3) |
            (((total -| 1) % 2) << 4) | (((total -| 2) % 2) << 5);
        const retained: u64 = @intFromBool(second == 1);
        row.* = old | (((last -| 2) % 2) << 6) | (retained << 7);
    }
    const pair = [_]u64{ 1, 2, 4, 8, 16, 32 };
    const result = try Domain.derive(&pair, &.{64}, .{ .complete = &rows });
    try equal(.impossible, std.meta.activeTag(result));
    try equal(0, result.impossible.question);
    try equal(64, (result.impossible.left ^ result.impossible.right) & 127);
    const refined = pair ++ [_]u64{128};
    const repair = try Domain.derive(&refined, &.{64}, .{ .complete = &rows });
    try equal(.exact, std.meta.activeTag(repair));
    for (rows, 0..) |row, expected| {
        const saved = try p.factor.answers(row, &refined);
        try equal(expected, try repair.exact.decode(saved));
    }
}

test "§7.1 a saved prefix supports either late selector in the declared order" {
    const alloc = std.testing.allocator;
    const context = p.run.context;
    var budget = d.DerivationLimits{};
    var image = try p.compiler.context.compileLate(alloc, .{ .tables = &.{ 193, 59 } }, &budget);
    defer image.deinit();
    var wrong = image.expected;
    wrong.binding[0] ^= 1;
    try fails(error.WrongPlan, context.admitLate(alloc, image.bytes, wrong, .{}));
    const plan = try context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    var stream = context.Late.initial(plan);
    try stream.push(.b);
    try stream.push(.a);
    try stream.push(.b);
    var buf: [p.run.cut_size]u8 = undefined;
    const saved = try stream.freeze(&buf);
    for ([_]bool{ false, true }, 0..) |answer, ordinal| {
        var trial = try context.Late.restore(plan, saved);
        try fails(error.InvalidSelector, trial.finish(2));
        try equal(answer, try trial.finish(@intCast(ordinal)));
        try fails(error.Finished, trial.push(.a));
        try fails(error.Finished, trial.push(.b));
        try fails(error.Finished, trial.finish(0));
        try fails(error.Finished, trial.finish(1));
    }
    var reversed = try p.compiler.context.compileLate(alloc, .{ .tables = &.{ 59, 193 } }, &budget);
    defer reversed.deinit();
    const other = try context.admitLate(alloc, reversed.bytes, reversed.expected, .{});
    defer other.deinit();
    try fails(error.WrongPlan, context.Late.restore(other, saved));
    buf[buf.len - 1] ^= 1;
    try fails(error.BadDigest, context.Late.restore(plan, saved));
}

const nested_guest = d.context.calls.Program{
    .replies = &.{ .bit, .byte },
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        .{ .input = .bit, .output = .bit },
    },
    .blocks = &.{
        .{ .signature = 0, .body = &.{
            .{ .request = .{ .site = 0, .payload = 0, .nested = 1 } },
        }, .result = 1 },
        .{ .signature = 0, .body = &.{
            .{ .close = .{ .block = 2 } },
            .{ .close = .{ .block = 4 } },
            .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
        }, .result = 3 },
        .{ .signature = 1, .body = &.{
            .{ .close = .{ .block = 3 } },
            .{ .close = .{ .block = 5 } },
            .{ .handle = .{ .body = 1, .argument = 0, .clause = 2, .allow_shallow = true } },
        }, .result = 3 },
        .{ .signature = 1, .body = &.{
            .{ .request = .{ .site = 1, .payload = 0, .repeatable = true } },
            .{ .bit_at = .{ .value = 1, .index = 7 } },
            .{ .perform = 2 },
        }, .result = 3 },
        .{ .signature = 2, .body = &.{.{ .negate = 0 }}, .result = 1 },
        .{ .signature = 2, .body = &.{}, .result = 0 },
    },
};

test "a linear caller joins one of two interpretations of a nested byte reply" {
    const alloc = std.testing.allocator;
    const dialog = p.run.context.Dialog;
    const names = [_]dialog.Name{ "identical import".*, "identical import".* };
    const program = try p.check.context.CheckedProgram.admit(alloc, nested_guest, .{});
    defer program.deinit();
    for ([_]u8{ 127, 128 }, [_]bool{ false, true }) |byte, high| {
        var fuel: usize = 128;
        const parent = try dialog.startLinear(alloc, program, true, &names, .{});
        defer parent.deinit();
        const prompt = (try parent.pump(&fuel)).request;
        try equal(true, prompt.nested);
        const child = try parent.beginNested(prompt, alloc, .{});
        defer child.deinit();
        const request = (try child.pump(&fuel)).request;
        try equal(.byte, request.reply_kind);
        const before = fuel;
        try fails(error.WrongSort, child.respond(request, .{ .value = high }, &fuel));
        try equal(before, fuel);
        const trial = try child.capture(request);
        const deep = try trial.forkReply(alloc, .{ .byte = byte }, null, .{});
        defer deep.deinit();
        const shallow = try trial.forkShallow(alloc, .{ .byte = byte }, .{});
        defer shallow.deinit();
        const inner = (try deep.pumpObserved(&fuel)).performed;
        const outer = (try shallow.pumpObserved(&fuel)).performed;
        try equal(5, inner.block);
        try equal(4, outer.block);
        try equal(high, inner.payload);
        try equal(high, outer.payload);
        try std.testing.expect(inner.attachment != outer.attachment);
        try equal(high, (try deep.pump(&fuel)).returned);
        try equal(!high, (try shallow.pump(&fuel)).returned);
        fuel = 0;
        try equal(false, try parent.join(prompt, shallow, &fuel));
        fuel = 1;
        try equal(true, try parent.join(prompt, shallow, &fuel));
        try equal(0, fuel);
        fuel = 1;
        try fails(error.NotWaiting, parent.join(prompt, deep, &fuel));
        try equal(1, fuel);
        try equal(!high, (try parent.pump(&fuel)).returned);
    }
}

test "a repeatable clause offers the suspended caller a different interpretation" {
    const alloc = std.testing.allocator;
    const dialog = p.run.context.Dialog;
    const program = try p.check.context.CheckedProgram.admit(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 3 } },
                .{ .handle = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successors = .{ .first = 3, .count = 1 },
                } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{ .{ .perform = 0 }, .{ .perform = 1 } }, .result = 2 },
            .{ .signature = 0, .body = &.{.{ .request = .{
                .site = 0,
                .payload = 0,
                .repeatable = true,
                .successor_target = .performer,
            } }}, .result = 1 },
            .{ .signature = 0, .body = &.{.{ .negate = 0 }}, .result = 1 },
        },
    }, .{});
    defer program.deinit();
    const guest = try dialog.start(alloc, program, false, &.{@splat('s')}, .{});
    defer guest.deinit();
    var fuel: usize = 64;
    const first = (try guest.pumpObserved(&fuel)).performed;
    try equal(2, first.block);
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    for ([_]bool{ true, false }) |go| {
        const copy = try trial.forkUnder(alloc, go, 0, .{});
        defer copy.deinit();
        const second = (try copy.pumpObserved(&fuel)).performed;
        try equal(3, second.block);
        try equal(go, second.payload);
        try std.testing.expect(first.attachment != second.attachment);
        try equal(!go, (try copy.pump(&fuel)).returned);
    }
}

test "a linear byte reply selects the inner or outer receiver exactly once" {
    const alloc = std.testing.allocator;
    const dialog = p.run.context.Dialog;
    var source = nested_guest;
    source.entry = 1;
    const program = try p.check.context.CheckedProgram.admit(alloc, source, .{});
    defer program.deinit();
    try equal(.bit, program.replyKind(0).?);
    try equal(.byte, program.replyKind(1).?);
    try equal(null, program.replyKind(2));
    const names = [_]dialog.Name{ @splat('a'), @splat('b') };
    inline for (.{ dialog.respond, dialog.replyShallow }, .{ 5, 4 }) |send, receiver| {
        for ([_]u8{ 127, 128 }, [_]bool{ false, true }) |byte, high| {
            const guest = try dialog.startLinear(alloc, program, true, &names, .{});
            defer guest.deinit();
            var fuel: usize = 32;
            const request = (try guest.pump(&fuel)).request;
            try equal(.byte, request.reply_kind);
            try equal(names[1], request.name);
            try fails(error.OneShot, guest.capture(request));
            fuel = 1;
            try fails(error.WrongSort, send(guest, request, .{ .value = high }, &fuel));
            try equal(1, fuel);
            fuel = 0;
            const answer = dialog.Reply{ .byte = byte };
            try equal(false, try send(guest, request, answer, &fuel));
            try equal(request, (try guest.pump(&fuel)).request);
            fuel = 1;
            try equal(true, try send(guest, request, answer, &fuel));
            try equal(0, fuel);
            fuel = 32;
            try fails(error.NotWaiting, send(guest, request, answer, &fuel));
            try equal(32, fuel);
            const receipt = (try guest.pumpObserved(&fuel)).performed;
            try equal(receiver, receipt.block);
            try equal(high, receipt.payload);
            try equal(if (receiver == 5) high else !high, (try guest.pump(&fuel)).returned);
        }
    }
}

const computed_guest = d.context.calls.Program{
    .operations = 1,
    .signatures = nested_guest.signatures,
    .blocks = &.{
        .{ .signature = 0, .body = &.{
            .{ .close = .{ .block = 1 } },
            .{ .close = .{ .block = 5 } },
            .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
        }, .result = 3 },
        .{ .signature = 1, .body = &.{
            .{ .close = .{ .block = 2 } },
            .{ .close = .{ .block = 3 } },
            .{ .close = .{ .block = 4 } },
            .{ .handle = .{
                .body = 1,
                .argument = 0,
                .clause = 2,
                .successors = .{ .first = 3, .count = 1 },
            } },
        }, .result = 4 },
        .{ .signature = 1, .body = &.{ .{ .perform = 0 }, .{ .perform = 1 } }, .result = 2 },
        .{ .signature = 1, .body = &.{
            .{ .close = .{ .block = 6 } },
            .{ .request = .{
                .site = 0,
                .payload = 0,
                .repeatable = true,
                .successor_target = .performer,
                .computation = 1,
            } },
        }, .result = 2 },
        .{ .signature = 2, .body = &.{.{ .negate = 0 }}, .result = 1 },
        .{ .signature = 2, .body = &.{}, .result = 0 },
        .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
    },
};

test "a computed reply observes its receiver before the suspended caller resumes" {
    const alloc = std.testing.allocator;
    const dialog = p.run.context.Dialog;
    const program = try p.check.context.CheckedProgram.admit(alloc, computed_guest, .{});
    defer program.deinit();
    const names = [_]dialog.Name{@splat('s')};
    const direct = try dialog.startLinear(alloc, program, false, &names, .{});
    defer direct.deinit();
    var fuel: usize = 32;
    const request = (try direct.pump(&fuel)).request;
    const before = fuel;
    try equal(true, try direct.replyWith(request, false, &fuel));
    try equal(before - 1, fuel);
    const guest = try dialog.start(alloc, program, false, &names, .{});
    defer guest.deinit();
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    const ambient = try trial.forkWith(alloc, false, null, .{});
    defer ambient.deinit();
    const ordinary = try trial.fork(alloc, true, .{});
    defer ordinary.deinit();
    for ([_]*dialog{ direct, ambient, ordinary }) |run| {
        fuel = 64;
        if (run != ordinary) {
            const computation = (try run.pumpObserved(&fuel)).performed;
            try equal(5, computation.block);
            try equal(false, computation.payload);
        }
        const caller = (try run.pumpObserved(&fuel)).performed;
        try equal(3, caller.block);
        try equal(run == ordinary, caller.payload);
        const next = (try run.pump(&fuel)).request;
        try fails(error.WrongRequest, run.reply(request, false, &fuel));
        try equal(true, try run.reply(next, !caller.payload, &fuel));
        try equal(dialog.Progress{ .returned = run != ordinary }, try run.pump(&fuel));
    }
    const selected = try trial.forkWith(alloc, false, 0, .{});
    defer selected.deinit();
    fuel = 64;
    const computation = (try selected.pumpObserved(&fuel)).performed;
    try equal(4, computation.block);
    try equal(false, computation.payload);
    const caller = (try selected.pumpObserved(&fuel)).performed;
    try equal(4, caller.block);
    try equal(true, caller.payload);
    try equal(computation.attachment, caller.attachment);
    try equal(dialog.Progress{ .returned = false }, try selected.pump(&fuel));
}

test {
    _ = @import("boolean_link.zig");
}

test "an external caller recovers a pending name and checks the resident receipt" {
    const alloc = std.testing.allocator;
    const run = p.run.context;
    const check_guest = p.check.context;
    const Dialog = run.Dialog;
    const capacity = run.Capacity{ .records = 4 };
    const program: d.context.calls.Program = .{
        .signatures = &.{.{ .input = .names, .output = .bit, .requests = true }},
        .replies = &.{.names},
        .blocks = &.{.{
            .signature = 0,
            .body = &.{
                .{ .literal = false },
                .{ .project = .{ .value = 0, .right = true } },
                .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
                .{ .project = .{ .value = 3, .right = false } },
                .{ .same_name = .{ 2, 4 } },
            },
            .result = 5,
        }},
    };
    const a: Dialog.Atom = @fromBackingInt(17);
    const b: Dialog.Atom = @fromBackingInt(91);
    const producer = try check_guest.CheckedProgram.issueRuntime(alloc, program, .{}, .{
        .promise = "match",
        .rules = "names",
        .observations = "answer",
        .dependencies = "",
    }, 4096);
    const image = producer.runtime().?;
    const loaded = blk: {
        defer producer.deinit();
        break :blk try check_guest.admit(alloc, image.bytes, image.identity, .{});
    };
    defer loaded.deinit();
    try equal(null, loaded.blockRef(1));
    try equal(5, loaded.blockRef(0).?.result);
    var fuel: usize = 128;
    const cut = blk: {
        const input = Dialog.Names{ .x = a, .y = b };
        const guest = try Dialog.startNames(alloc, loaded, input, &.{@splat('a')}, capacity);
        defer guest.deinit();
        const held = try guest.capture((try guest.pump(&fuel)).request);
        break :blk try held.checkpoint(alloc, 4096);
    };
    defer cut.deinit();
    const restored = try Dialog.Trial.restore(alloc, loaded, cut.bytes, cut.point, .{
        .capacity = capacity,
    });
    defer restored.deinit();
    const trial = restored.trial();
    try fails(error.WrongSort, trial.fork(alloc, false, capacity));
    for ([_]Dialog.Atom{ a, b }) |late| {
        const reply = Dialog.Reply{ .names = .{ .x = late, .y = a } };
        const guest = try trial.forkReply(alloc, reply, null, capacity);
        defer guest.deinit();
        try equal(late == b, (try guest.pump(&fuel)).returned);
        var resident: p.host.context.Resident = .{};
        const opened = try resident.openTerminal(guest);
        const owner = opened.session;
        const Observe = error{ Busy, NotOwner, StaleReceipt };
        const Reobserve = Observe || error{ Finished, Overflow };
        const renewed: Reobserve!p.host.context.Receipt =
            owner.reobserve(opened.handle, opened.receipt, 0);
        const next = try renewed;
        try fails(error.StaleReceipt, owner.observe(opened.handle, opened.receipt));
        const observed: Observe!Dialog.Terminal = owner.observe(opened.handle, next);
        try equal(try guest.terminal(), try observed);
    }
}

test "§5.4 a downstream caller settles a waiting cleanup with its renewed byte request" {
    const alloc = std.testing.allocator;
    const Protected = p.run.context.Protected;
    const program = try p.check.context.CheckedProgram.admit(alloc, .{
        .replies = &.{.byte},
        .products = &.{.{ .left = .byte, .right = .byte }},
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .{ .record = 0 }, .output = .bit, .requests = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .capture = .byte, .body = &.{
                .{ .bit_at = .{ .value = 1, .index = 0 } },
                .{ .request = .{ .site = 0, .payload = 2 } },
                .{ .bit_at = .{ .value = 3, .index = 7 } },
            }, .result = 4 },
        },
    }, .{});
    defer program.deinit();
    const duties = [_]Protected.Duty{.{ .block = 1, .resource = 17 }};
    for ([_]u8{ 127, 128 }) |byte| {
        const guest = try Protected.start(alloc, program, true, &.{@splat('C')}, &duties, 1, .{});
        var fuel: usize = 16;
        const old = (try guest.pump(&fuel)).request;
        try equal(.byte, old.reply_kind);
        try equal(true, old.payload);
        const pending = guest.pendingCleanup().?;
        try equal(old, pending.binding);
        const acquired = Protected.Acquired{
            .operation = pending.operation,
            .reply = .{ .byte = byte },
        };
        try guest.cancel(9);
        const before = fuel;
        const live = (try guest.pump(&fuel)).request;
        try fails(error.WrongRequest, guest.respond(old, .{ .byte = byte }, &fuel));
        try equal(before, fuel);
        try equal(1, guest.status().remaining);
        try equal(pending.operation, guest.pendingCleanup().?.operation);
        try equal(true, try guest.respondAcquired(live, acquired, &fuel));
        try std.testing.expect(try guest.pump(&fuel) == .settled);
        const status = guest.status();
        try equal(0, status.remaining);
        try equal(true, status.root.?.returned);
        if (byte < 128) {
            try equal(17, status.primary.?.cleanup_failed);
        } else {
            try equal(true, status.primary.?.returned);
        }
        try guest.deinit();
    }
}

test "§9.6 a refused call preserves the increment owed on a nested return" {
    const alloc = std.testing.allocator;
    const periodic = d.context.periodic;
    const compiler = p.compiler.context;
    var limits = d.DerivationLimits{};
    var machine = blk: {
        const sites = try alloc.dupe(periodic.Site, &.{
            .{ .width = 2 },
            .{ .width = 0, .grant = 1 },
        });
        defer alloc.free(sites);
        const word = try alloc.dupe(u8, &.{ 23, 23, 59 });
        defer alloc.free(word);
        break :blk try compiler.compilePeriodic(alloc, .{
            .sites = sites,
            .initial = 0,
            .cleanup = .{ .up, .reset },
            .read = word,
        }, &limits);
    };
    defer machine.deinit(alloc);

    var calls: [2]p.run.context.Periodic = undefined;
    for (&calls, [_]usize{ 0b01, 0b10 }) |*call, flags| {
        call.* = .{ .cells = machine.cells, .state = machine.entries[flags] };
        try equal(null, try call.step(.ret));
        try equal(23, (try call.step(.read)).?);
        try equal(null, try call.step(.down));
        try equal(null, try call.step(.up));
        const pending = call.state;
        try fails(error.Refused, call.step(.down));
        try equal(pending, call.state);
        try equal(23, (try call.step(.read)).?);
    }

    var scratch: [16]periodic.Step = undefined;
    const script = (try compiler.distinguishPeriodic(
        machine.cells,
        calls[0].state,
        calls[1].state,
        &scratch,
        &limits,
    )) orelse return error.ExpectedDistinction;
    var replay = calls;
    var distinct = false;
    for (script) |step| {
        if (try replay[0].step(step) != try replay[1].step(step)) distinct = true;
    }
    try std.testing.expect(distinct);

    for (&calls, [_]u8{ 23, 59 }) |*call, answer| {
        try equal(null, try call.step(.ret));
        try equal(answer, (try call.step(.read)).?);
    }
}

test "§6.2 a product-free guest restores two distinct naturals and an alias" {
    const alloc = std.testing.allocator;
    const run = p.run.context;
    const program = try p.check.context.CheckedProgram.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .replies = &.{.bit},
        .blocks = &.{.{ .signature = 0, .body = &.{
            .zero,
            .{ .prepend = .{ .high = 1, .low = std.math.maxInt(u32) } },
            .{ .copy = 2 },
            .{ .increment = 3 },
            .{ .is_zero = 4 },
            .{ .request = .{ .site = 0, .payload = 5, .repeatable = true } },
            .{ .odd = 2 },
            .{ .odd = 3 },
            .{ .both = .{ 7, 8 } },
            .{ .odd = 4 },
            .{ .xor_bits = .{ 9, 10 } },
            .{ .both = .{ 6, 11 } },
        }, .result = 12 }},
    }, .{}, .{
        .promise = "carry",
        .rules = "natural",
        .observations = "zero then parity",
        .dependencies = "",
    }, 1024);
    defer program.deinit();
    const cap = run.Capacity{ .frames = 1, .values = 13, .records = 3, .limbs = 3 };
    const cut = blk: {
        const guest = try run.Dialog.start(alloc, program, false, &.{@splat('N')}, cap);
        defer guest.deinit();
        var fuel: usize = 8;
        const request = (try guest.pump(&fuel)).request;
        try equal(false, request.payload);
        try equal(0, fuel);
        const trial = try guest.capture(request);
        break :blk try trial.checkpoint(alloc, 1024);
    };
    defer cut.deinit();
    const header = try d.trial_cut.header(cut.bytes, 1024);
    try fails(error.TooLarge, d.trial_cut.parse(header.rest, .{ .max_limbs = 2 }));
    const wire = try d.trial_cut.parse(header.rest, .{ .max_limbs = 3 });
    try equal(3, wire.limbs);
    try equal(3, wire.records);
    const saved = try run.Dialog.Trial.restore(alloc, program, cut.bytes, cut.point, .{
        .capacity = cap,
    });
    defer saved.deinit();
    for ([_]bool{ false, true }) |answer| {
        const branch = try saved.trial().fork(alloc, answer, cap);
        defer branch.deinit();
        var fuel: usize = 32;
        try equal(answer, (try branch.pump(&fuel)).returned);
    }
}

test "§9.6 the private operation can call a returned closure over a local helper" {
    const alloc = std.testing.allocator;
    const calls = d.context.calls;
    const classify = p.compiler.context.classifyOffer;
    var step = [_]calls.Op{ .{ .read = 1 }, .{ .increment = 2 }, .{ .write = .{ 1, 3 } } };
    const source = calls.Program{
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .{ .function = 0 } },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .zero,
                .{ .fresh = 1 },
                .{ .close = .{ .block = 1, .capture = 2 } },
                .{ .call = .{ 3, 0 } },
                .{ .read = 2 },
                .{ .odd = 5 },
            }, .result = 6 },
            .{ .signature = 0, .capture = .natural_cell, .body = &.{
                .{ .close = .{ .block = 2, .capture = 1 } },
                .{ .call = .{ 2, 0 } },
                .{ .call = .{ 3, 0 } },
            }, .result = 4 },
            .{ .signature = 1, .capture = .natural_cell, .body = &.{
                .{ .close = .{ .block = 3, .capture = 1 } },
                .{ .close = .{ .block = 4, .capture = 2 } },
            }, .result = 3 },
            .{ .signature = 0, .capture = .natural_cell, .body = &step, .result = 0 },
            .{ .signature = 0, .capture = .{ .function = 0 }, .body = &.{
                .{ .call = .{ 1, 0 } },
            }, .result = 2 },
        },
    };
    const before = try p.check.context.CheckedProgram.admit(alloc, source, .{});
    defer before.deinit();
    step[1] = .{ .pred0 = 2 };
    const after = try p.check.context.CheckedProgram.admit(alloc, source, .{});
    defer after.deinit();
    var limits = d.DerivationLimits{};
    try equal(p.compiler.context.Offer.up, try classify(before, 1, &limits));
    try fails(error.Unsupported, classify(after, 1, &limits));
    for ([_]bool{ true, false }) |odd| {
        const program = if (odd) before else after;
        const guest = try p.run.context.Guest.start(alloc, program, false, .{
            .records = 2,
            .limbs = 1,
        });
        defer guest.deinit();
        var fuel: usize = 64;
        try equal(@as(?bool, odd), try guest.pump(&fuel));
    }
}
