const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Capacity = p.run.context.Capacity;
const Dialog = p.run.context.Dialog;
const Trial = Dialog.Trial;
const alloc = std.testing.allocator;
const refuse = std.testing.failing_allocator;
const equal = std.testing.expectEqual;
const slices = std.testing.expectEqualSlices;
const fails = std.testing.expectError;
const names = [_]Dialog.Name{@splat('N')};
const product = d.Product{ .left = .natural, .right = .natural };

fn checkPair(event: Dialog.Event, left: []const u32, right: []const u32) !void {
    const row = event.observed.record;
    try equal(0, row.product());
    try slices(u32, left, row.left().natural);
    try slices(u32, right, row.right().natural);
}

test "§6.2 zero, prepending zero and saturated predecessor need no limbs" {
    const program = try Checked.admit(alloc, .{
        .products = &.{product},
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{
            .zero,
            .{ .prepend = .{ .high = 1, .low = 0 } },
            .{ .pred0 = 2 },
            .{ .pair = .{ .product = 0, .left = 2, .right = 3 } },
            .{ .observe = 4 },
            .{ .is_zero = 3 },
            .{ .require_true = 6 },
            .{ .odd = 1 },
        }, .result = 8 }},
    }, .{});
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &.{}, .{ .records = 4 });
    defer guest.deinit();
    var fuel: usize = 16;
    try checkPair(try guest.pumpObserved(&fuel), &.{}, &.{});
    try equal(false, (try guest.pump(&fuel)).returned);
}

test "§6.2 prepend retains its high part and exposes the new least significant limb" {
    const program = try Checked.admit(alloc, .{
        .products = &.{product},
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{
            .zero,
            .{ .prepend = .{ .high = 1, .low = 0x11223344 } },
            .{ .prepend = .{ .high = 2, .low = 0xfedcba91 } },
            .{ .pair = .{ .product = 0, .left = 2, .right = 3 } },
            .{ .observe = 4 },
            .{ .odd = 3 },
        }, .result = 6 }},
    }, .{});
    defer program.deinit();
    const cap = Capacity{ .records = 4, .limbs = 3 };
    const guest = try Dialog.start(alloc, program, false, &.{}, cap);
    defer guest.deinit();
    try checkPair(try observe(guest, 6), &.{0x11223344}, &.{ 0xfedcba91, 0x11223344 });
    var fuel: usize = 2;
    try equal(true, (try guest.pump(&fuel)).returned);
}

test "§6.1 natural, bit, byte and location operands cannot substitute for each other" {
    var body = [_]d.Op{ .zero, .{ .fresh = 1 }, .{ .byte = 1 }, .{ .fresh = 3 }, .zero };
    const invalid = [_]d.Op{
        .{ .prepend = .{ .high = 3, .low = 1 } },
        .{ .increment = 0 },
        .{ .pred0 = 2 },
        .{ .is_zero = 3 },
        .{ .odd = 0 },
        .{ .read = 1 },
        .{ .write = .{ 2, 3 } },
        .{ .write = .{ 4, 1 } },
        .{ .pair = .{ .product = 0, .left = 1, .right = 2 } },
    };
    for (invalid) |op| {
        body[4] = op;
        try fails(error.WrongSort, Checked.admit(alloc, .{
            .signatures = &.{.{ .input = .bit, .output = .bit }},
            .products = &.{product},
            .blocks = &.{.{ .signature = 0, .body = &body, .result = 0 }},
        }, .{}));
    }
}

const power = [_]u32{ 0, 0, 0, 0, 1 };
const predecessor: [4]u32 = @splat(std.math.maxInt(u32));

const factory = d.Block{ .signature = 1, .body = &.{
    .zero,
    .{ .increment = 1 },
    .{ .prepend = .{ .high = 2, .low = 0 } },
    .{ .prepend = .{ .high = 3, .low = 0 } },
    .{ .prepend = .{ .high = 4, .low = 0 } },
    .{ .prepend = .{ .high = 5, .low = 0 } },
    .{ .pair = .{ .product = 0, .left = 6, .right = 1 } },
}, .result = 7 };

const decrement = d.Block{ .signature = 2, .capture = .natural_cell, .body = &.{
    .{ .pred0 = 0 },
    .{ .write = .{ 1, 2 } },
}, .result = 2 };

const root = d.Block{ .signature = 0, .body = &.{
    .{ .close = .{ .block = 1 } },
    .{ .call = .{ 1, 0 } },
    .{ .project = .{ .value = 2, .right = false } },
    .{ .fresh = 3 },
    .{ .copy = 4 },
    .{ .close = .{ .block = 2, .capture = 5 } },
    .{ .is_zero = 3 },
    .{ .request = .{ .site = 0, .payload = 7, .repeatable = true } },
    .{ .observe = 2 },
    .{ .read = 4 },
    .{ .call = .{ 6, 10 } },
    .{ .read = 4 },
    .{ .pair = .{ .product = 0, .left = 3, .right = 12 } },
    .{ .observe = 13 },
    .{ .increment = 11 },
    .{ .pair = .{ .product = 0, .left = 12, .right = 15 } },
    .{ .observe = 16 },
    .{ .odd = 12 },
    .{ .odd = 15 },
    .{ .require_true = 18 },
    .{ .xor_bits = .{ 8, 19 } },
}, .result = 21 };

const source = d.Program{
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = .bit, .output = .{ .record = 0 } },
        .{ .input = .natural, .output = .natural },
    },
    .products = &.{product},
    .blocks = &.{ root, factory, decrement },
    .replies = &.{.bit},
};
const compact = Capacity{
    .frames = 1,
    .values = root.first() + root.body.len,
    .closures = 2,
    .cells = 1,
    .records = 3,
    .limbs = power.len,
};

fn capture(guest: *Dialog) !*const Trial {
    var fuel: usize = 64;
    const request = (try guest.pump(&fuel)).request;
    try equal(names[0], request.name);
    try equal(false, request.payload);
    for (0..128) |_| {
        fuel = 1;
        const trial = try guest.captureStep(request, &fuel);
        try equal(0, fuel);
        if (trial) |ready| return ready;
    }
    return error.CaptureStalled;
}

fn observe(branch: *Dialog, steps: usize) !Dialog.Event {
    for (0..steps) |i| {
        var fuel: usize = 0;
        try equal(Dialog.Event.paused, try branch.pumpObserved(&fuel));
        fuel = 1;
        const event = try branch.pumpObserved(&fuel);
        try equal(0, fuel);
        if (i + 1 == steps) return event;
        try equal(Dialog.Event.paused, event);
    }
    return error.MissingObservation;
}

fn oneShort(exact: Capacity) [2]Capacity {
    var result = [2]Capacity{ exact, exact };
    result[0].records -= 1;
    result[1].limbs -= 1;
    return result;
}

fn branches(trial: *const Trial) !void {
    var exact = compact;
    exact.frames += 1;
    exact.values += decrement.first() + decrement.body.len;
    exact.records += 4;
    exact.limbs += predecessor.len + power.len;
    for ([_]bool{ false, true }) |reply| {
        const branch = try trial.fork(alloc, reply, exact);
        defer branch.deinit();
        const copied = 1 + 3 + 1 + 2 + 8 + 1 + power.len;
        try checkPair(try observe(branch, copied + 2), &power, &.{});
        try checkPair(try observe(branch, 8 + power.len), &power, &predecessor);
        try checkPair(try observe(branch, 3 + power.len), &predecessor, &power);
        var fuel: usize = 5;
        try equal(reply, (try branch.pump(&fuel)).returned);
    }
    for (oneShort(exact)) |short| {
        const branch = try trial.fork(alloc, true, short);
        defer branch.deinit();
        var fuel: usize = 128;
        try fails(error.NoSpace, branch.pump(&fuel));
    }
}

const prefix = [_]u8{ 2, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0 } ++
    [_]u8{ 6, 0, 0, 0, 0, 0, 9, 0, 3, 0, 0, 0, 9, 0, 6, 0, 0, 0 };
const digits = [_]u8{ 7, 0, 11, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0 } ++
    @as([16]u8, @splat(0)) ++ [_]u8{ 1, 0, 0, 0 };
const graph = prefix ++ digits ++
    [_]u8{ 3, 0, 12, 0, 0, 0, 1, 0, 9, 0, 3, 0, 0, 0 } ++
    [_]u8{ 2, 0, 2, 0, 0, 0, 2, 0, 0, 0, 1, 4, 0, 4, 0, 0, 0 } ++
    [_]u8{ 7, 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };

fn tamper(program: *const Checked, cut: anytype) !void {
    const start = cut.bytes.len - (4 + 1 + 3 * 8) - graph.len;
    try slices(u8, &graph, cut.bytes[start..][0..graph.len]);
    const node = start + prefix.len;
    const cell = node + digits.len;
    const bad = try alloc.dupe(u8, cut.bytes);
    defer alloc.free(bad);
    for ([_]usize{ node + 2, cell - 4, cell + 2, cell + 10 }) |offset| {
        bad[offset] ^= 1;
        bad[16..48].* = p.data.envelope.digest(bad[0..16], bad[48..]);
        const arena = if (offset < cell) refuse else alloc;
        try fails(error.Malformed, Trial.decodeInert(arena, program, bad, .{
            .capacity = compact,
        }));
        bad[offset] ^= 1;
    }
    @memset(bad[node + 6 ..][0..8], 0xff);
    bad[16..48].* = p.data.envelope.digest(bad[0..16], bad[48..]);
    try fails(error.TooLarge, Trial.decodeInert(refuse, program, bad, .{
        .capacity = compact,
    }));
    @memcpy(bad, cut.bytes);
    bad[node + 14] = 1;
    bad[16..48].* = p.data.envelope.digest(bad[0..16], bad[48..]);
    try Trial.decodeInert(alloc, program, bad, .{ .capacity = compact });
    try fails(error.IdentityMismatch, Trial.restore(alloc, program, bad, cut.point, .{
        .capacity = compact,
    }));
}

test "§6.2 and §10.2 carry and borrow through a shared cell on warm and restored forks" {
    const issued = try Checked.issueRuntime(alloc, source, .{}, .{
        .promise = "one decrement",
        .rules = "literal",
        .observations = "value before and after",
        .dependencies = "",
    }, 4096);
    defer issued.deinit();
    const image = issued.runtime().?;
    const program = try p.check.context.admit(alloc, image.bytes, image.identity, .{});
    defer program.deinit();
    const cut = blk: {
        var initial = compact;
        initial.frames += 1;
        initial.values += factory.first() + factory.body.len;
        initial.records = 7;
        initial.limbs = 15;
        const guest = try Dialog.start(alloc, issued, false, &names, initial);
        defer guest.deinit();
        const trial = try capture(guest);
        for (oneShort(compact)) |short| {
            try fails(error.NoSpace, trial.fork(alloc, true, short));
        }
        try branches(trial);
        break :blk try trial.checkpoint(alloc, 1024);
    };
    defer cut.deinit();
    try tamper(program, cut);
    for (oneShort(compact)) |short| {
        try fails(error.TooLarge, Trial.restore(refuse, program, cut.bytes, cut.point, .{
            .capacity = short,
        }));
    }
    const copy = try alloc.dupe(u8, cut.bytes);
    defer alloc.free(copy);
    const restored = try Trial.restore(alloc, program, copy, cut.point, .{ .capacity = compact });
    defer restored.deinit();
    @memset(copy, 0);
    try branches(restored.trial());
    const saved = try restored.trial().checkpoint(alloc, cut.bytes.len);
    defer saved.deinit();
    try slices(u8, cut.bytes, saved.bytes);
}

const contract: Checked.Contract = .{
    .promise = "P",
    .rules = "R",
    .observations = "O",
    .dependencies = "D",
};

const cache_prefix = [_]d.Op{
    .zero,
    .{ .prepend = .{ .high = 1, .low = 0xfedcba98 } },
    .{ .increment = 2 },
    .{ .pred0 = 3 },
    .{ .is_zero = 4 },
    .{ .odd = 3 },
    .{ .pair = .{ .product = 0, .left = 3, .right = 6 } },
    .{ .project = .{ .value = 7, .right = false } },
    .{ .fresh = 8 },
    .{ .copy = 9 },
    .{ .close = .{ .block = 1, .capture = 10 } },
    .{ .call = .{ 11, 2 } },
    .{ .read = 12 },
    .{ .copy = 13 },
};
const input_sort = d.Signature{ .input = .bit, .output = .bit };
const signatures = [_]d.Signature{ input_sort, .{ .input = .natural, .output = .natural_cell } };
fn cacheProgram(ops: []const d.Op, result: usize, blocks: *[2]d.Block) d.Program {
    blocks.* = .{
        .{ .signature = 0, .body = ops, .result = result },
        .{
            .signature = 1,
            .capture = .natural_cell,
            .body = &.{.{ .write = .{ 1, 0 } }},
            .result = 1,
        },
    };
    return .{
        .products = &.{.{ .left = .natural, .right = .bit }},
        .signatures = &signatures,
        .blocks = blocks,
    };
}

test "§6.1 cache reconstruction through distant projections, calls, aliases and cells" {
    const suffix = [_]d.Op{
        .{ .write = .{ 9, 1 } },
        .{ .write = .{ 10, 2 } },
        .{ .write = .{ 12, 3 } },
        .{ .write = .{ 9, 4 } },
        .{ .both = .{ 5, 6 } },
        .{ .write = .{ 10, 8 } },
        .{ .write = .{ 12, 13 } },
        .{ .odd = 14 },
    };
    const ops = cache_prefix ++ @as([193]d.Op, @splat(.{ .copy = 0 })) ++ suffix;
    var blocks: [2]d.Block = undefined;
    const program = cacheProgram(&ops, ops.len, &blocks);
    const issued = try Checked.issueRuntime(alloc, program, .{}, contract, 8192);
    defer issued.deinit();
    const image = issued.runtime().?;
    const loaded = try p.check.context.admit(alloc, image.bytes, image.identity, .{});
    defer loaded.deinit();
    const expected = [_]d.Sort{
        .bit,          .natural,      .natural,      .natural,
        .natural,      .bit,          .bit,          .{ .record = 0 },
        .natural,      .natural_cell, .natural_cell, .{ .function = 1 },
        .natural_cell, .natural,      .natural,
    } ++ @as([193]d.Sort, @splat(.bit)) ++ [_]d.Sort{
        .unit, .unit, .unit, .unit, .bit, .unit, .unit, .bit,
    };
    for ([_]*const Checked{ issued, loaded }) |saved| {
        var sorts: [expected.len]d.Sort = undefined;
        try saved.slotSorts(0, &sorts);
        try std.testing.expectEqualDeep(&expected, &sorts);
        try std.testing.expectEqualDeep(program.blocks[0], saved.block(0).?);
        try std.testing.expectEqualDeep(program.blocks[1], saved.block(1).?);
        try std.testing.expectEqualDeep(program.signatures[1], saved.signature(1).?);
    }
}

test "§10.2 natural wire tags, operands and rehashed malformed variants" {
    var blocks: [2]d.Block = undefined;
    const program = cacheProgram(&cache_prefix, 5, &blocks);
    const issued = try Checked.issueRuntime(alloc, program, .{}, contract, 8192);
    defer issued.deinit();
    const image = issued.runtime().?;
    try slices(u8, &.{ 11, 0, 2, 0 }, image.bytes[128..132]);
    try slices(u8, &.{ 11, 0, 12, 0 }, image.bytes[148..152]);
    try slices(u8, &.{
        25,   0,
        26,   0,
        1,    0,
        0,    0,
        0x98, 0xba,
        0xdc, 0xfe,
        27,   0,
        2,    0,
        0,    0,
        28,   0,
        3,    0,
        0,    0,
        29,   0,
        4,    0,
        0,    0,
        30,   0,
        3,    0,
        0,    0,
    }, image.bytes[193..229]);

    const bad = try alloc.dupe(u8, image.bytes);
    defer alloc.free(bad);
    for ([_]struct { usize, u8, anyerror }{
        .{ 128, 12, error.InvalidProduct },
        .{ 148, 3, error.WrongSort },
        .{ 150, 11, error.WrongSort },
        .{ 152, 1, error.UndeclaredEffect },
        .{ 153, 1, error.UndeclaredEffect },
        .{ 193, 0, error.Unsupported },
        .{ 195, 255, error.Unsupported },
        .{ 197, 2, error.InvalidSlot },
        .{ 197, 0, error.WrongSort },
        .{ 200, 255, error.InvalidSlot },
        .{ 207, 3, error.InvalidSlot },
        .{ 213, 4, error.InvalidSlot },
        .{ 219, 5, error.InvalidSlot },
        .{ 225, 6, error.InvalidSlot },
        .{ 225, 5, error.WrongSort },
    }) |change| {
        @memcpy(bad, image.bytes);
        bad[change[0]] = change[1];
        bad[16..48].* = p.data.envelope.digest(bad[0..16], bad[48..]);
        const id = p.check.Identity{ .binding = bad[50..82].*, .digest = bad[16..48].* };
        try fails(change[2], p.check.context.admit(refuse, bad, id, .{}));
    }
}

test "§6.2 private carries preserve cleanup on cancellation and exhaustion" {
    const Protected = p.run.context.Protected;
    const program = try Checked.admit(alloc, .{
        .products = &.{.{ .left = .byte, .right = .byte }},
        .signatures = &.{
            input_sort,
            .{ .input = .{ .record = 0 }, .output = .bit },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .zero,
                .{ .prepend = .{ .high = 1, .low = std.math.maxInt(u32) } },
                .{ .increment = 2 },
                .{ .odd = 3 },
            }, .result = 4 },
            .{ .signature = 1, .capture = .byte, .body = &.{
                .{ .observe = 0 },
                .{ .literal = true },
            }, .result = 3 },
        },
    }, .{});
    defer program.deinit();
    const duties = [_]Protected.Duty{.{ .block = 1, .resource = 123 }};
    for ([_]bool{ false, true }) |cancel| {
        const cap = Capacity{ .frames = 1, .values = 5, .records = 3, .limbs = 2 };
        const guest = try Protected.start(alloc, program, false, &.{}, &duties, 0, cap);
        var fuel: usize = 4;
        try std.testing.expect(try guest.pump(&fuel) == .paused);
        try equal(0, fuel);
        try std.testing.expect(try guest.pump(&fuel) == .paused);
        try equal(null, guest.status().root);
        if (cancel) {
            try guest.cancel(13);
        } else {
            fuel = 1;
            try fails(error.NoSpace, guest.pump(&fuel));
            try equal(0, fuel);
            try equal(null, guest.status().root);
            try guest.dispose();
        }
        try equal(1, guest.status().remaining);
        fuel = 4;
        const reason = (try guest.pump(&fuel)).observed.record;
        try equal(@as(u8, if (cancel) 2 else 3), reason.left().byte);
        try equal(@as(u8, if (cancel) 13 else 0), reason.right().byte);
        try std.testing.expect(try guest.pump(&fuel) == .settled);
        try equal(0, fuel);
        try equal(0, guest.status().remaining);
        try guest.deinit();
    }
}

test "§10.3 odd limb capacity preserves a fixed-buffer prefix on failure and release" {
    const Guest = p.run.context.Guest;
    const program = try Checked.admit(alloc, .{
        .signatures = &.{input_sort},
        .blocks = &.{.{ .signature = 0, .body = &.{
            .zero,
            .{ .prepend = .{ .high = 1, .low = std.math.maxInt(u32) } },
            .{ .increment = 2 },
            .{ .odd = 3 },
        }, .result = 4 }},
    }, .{});
    defer program.deinit();
    const cap = Capacity{
        .frames = 1,
        .values = 5,
        .closures = 0,
        .cells = 0,
        .records = 3,
        .limbs = 3,
    };
    var bytes: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    const a = fixed.allocator();
    const prior = try a.alloc(u8, 3);
    @memcpy(prior, "abc");
    const first = try Guest.start(a, program, false, cap);
    const exact = fixed.end_index;
    first.deinit();
    try equal(prior.len, fixed.end_index);
    fixed.buffer = bytes[0 .. exact - 1];
    try fails(error.OutOfMemory, Guest.start(a, program, false, cap));
    try equal(prior.len, fixed.end_index);
    fixed.buffer = bytes[0..exact];
    var huge = cap;
    huge.limbs = std.math.maxInt(usize);
    try fails(error.OutOfMemory, Guest.start(a, program, false, huge));
    try equal(prior.len, fixed.end_index);
    const retry = try Guest.start(a, program, false, cap);
    var fuel: usize = 7;
    try equal(@as(?bool, false), try retry.pump(&fuel));
    try equal(0, fuel);
    retry.deinit();
    try equal(prior.len, fixed.end_index);
    try slices(u8, "abc", prior);
}

test "§10.2 replay every private step across copying, borrow, carry and prepending" {
    const Cursor = p.run.context.Cursor;
    const main = d.Block{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .call = .{ 1, 0 } },
        .{ .project = .{ .value = 2, .right = false } },
        .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
        .{ .pred0 = 3 },
        .{ .increment = 5 },
        .{ .prepend = .{ .high = 6, .low = 42 } },
        .{ .pair = .{ .product = 0, .left = 5, .right = 7 } },
        .{ .observe = 8 },
    }, .result = 4 };
    var terms = source;
    terms.blocks = &.{ main, factory };
    const program = try Checked.issueRuntime(alloc, terms, .{}, .{
        .promise = "one reply",
        .rules = "literal",
        .observations = "limbs",
        .dependencies = "",
    }, 2048);
    defer program.deinit();
    const cap = Capacity{ .frames = 2, .values = 24, .records = 8, .limbs = 24, .closures = 1 };
    const cut = blk: {
        const guest = try Dialog.start(alloc, program, false, &names, cap);
        defer guest.deinit();
        break :blk try (try capture(guest)).checkpoint(alloc, 2048);
    };
    defer cut.deinit();
    const input = Cursor.Input{
        .identity = 4,
        .answer = true,
        .initial_epoch = 2,
        .capacity = cap,
    };
    const limits = Cursor.Limits{ .guest = .{ .capacity = cap } };
    const active = try Cursor.begin(alloc, program, cut.bytes, cut.point, input, limits.guest);
    defer active.deinit();
    var total: usize = 0;
    for (0..80) |tick| {
        const saved = try active.checkpoint(alloc, 4096);
        defer saved.deinit();
        const cold = try Cursor.restore(alloc, program, saved.bytes, saved.point, limits);
        defer cold.deinit();
        var fuel: usize = 100;
        try checkPair(try cold.pump(&fuel), &predecessor, &([_]u32{42} ++ power));
        if (tick == 0) total = 100 - fuel;
        try equal(total, tick + 100 - fuel);
        fuel = 1;
        const event = try active.pump(&fuel);
        if (tick + 1 == total) {
            try checkPair(event, &predecessor, &([_]u32{42} ++ power));
            try std.testing.expect(total > 30);
            return;
        }
        try equal(Dialog.Event.paused, event);
    }
    return error.Stalled;
}
