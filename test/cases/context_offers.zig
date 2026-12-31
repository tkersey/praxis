const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const Trial = Dialog.Trial;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

const names = [_]Dialog.Name{@splat('K')};
const capacity = p.run.context.Capacity{ .records = 16, .limbs = 16 };
const callback = d.Sort{ .function = 0 };
const no = d.Op{ .literal = false };

fn source(blocks: []const d.Block) d.Program {
    return .{
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = callback, .output = .bit, .requests = true },
        },
        .products = &.{.{ .left = .natural, .right = .bit }},
        .replies = &.{.bit},
        .blocks = blocks,
    };
}

fn close(block: usize, capture: usize) d.Op {
    return .{ .close = .{ .block = block, .capture = capture } };
}

fn call(f: usize, x: usize) d.Op {
    return .{ .call = .{ f, x } };
}

fn pair(n: usize, bit: usize) d.Op {
    return .{ .pair = .{ .product = 0, .left = n, .right = bit } };
}

const Roots = struct { up: usize, visit: usize, down: usize };
const direct = Roots{ .up = 1, .visit = 2, .down = 3 };
const indirect = Roots{ .up = 3, .visit = 1, .down = 2 };

const increment = d.Block{ .signature = 0, .capture = .natural_cell, .body = &.{
    .{ .read = 1 },
    .{ .increment = 2 },
    .{ .write = .{ 1, 3 } },
    no,
}, .result = 5 };

const visit = d.Block{ .signature = 1, .capture = .natural_cell, .body = &.{
    no,
    call(0, 2),
    .{ .read = 1 },
    .{ .odd = 4 },
    close(4, 0),
    call(6, 5),
}, .result = 2 };

const when_odd = d.Block{
    .signature = 0,
    .capture = callback,
    .body = &.{no},
    .result = 2,
    .branch = .{ .when = 0, .target = 5 },
};
const again = d.Block{ .signature = 0, .capture = callback, .body = &.{call(1, 0)}, .result = 0 };

fn down(comptime roots: Roots) d.Block {
    return comptime .{
        .signature = 1,
        .capture = .natural_cell,
        .body = &.{
            .{ .read = 1 },
            .{ .is_zero = 2 },
            .{ .pred0 = 2 },
            .{ .write = .{ 1, 4 } },
            no,
            call(0, 6),
        },
        .result = 6,
        .branch = .{ .when = 3, .target = roots.up },
    };
}

const toggle = d.Block{ .signature = 0, .capture = .cell, .body = &.{
    .{ .read = 1 },
    .{ .negate = 2 },
    .{ .write = .{ 1, 3 } },
}, .result = 3 };

fn terms(comptime r: Roots, comptime seed: u2) [11]d.Block {
    return comptime blk: {
        var blocks: [11]d.Block = undefined;
        blocks[0] = .{ .signature = 0, .body = &.{
            .zero,
            .{ .fresh = 1 },
            .{ .copy = 2 },
            close(r.up, 3),
            no,
            if (seed & 2 != 0) call(4, 5) else .{ .copy = 5 },
            close(r.down, 3),
            close(6, 2),
            call(7, 8),
            close(r.visit, 3),
            .{ .fresh = 5 },
            close(9, 11),
            call(10, 12),
            .{ .read = 11 },
            .{ .read = 2 },
            pair(15, 14),
            .{ .observe = 16 },
            call(10, 4),
            .{ .read = 3 },
            pair(19, 18),
            .{ .observe = 20 },
        }, .result = 9 };
        blocks[r.up] = if (r.up == direct.up) increment else .{
            .signature = 0,
            .capture = .natural_cell,
            .body = &.{ .{ .copy = 1 }, close(10, 2), call(3, 0), .{ .xor_bits = .{ 4, 4 } } },
            .result = 5,
        };
        blocks[r.visit] = visit;
        blocks[r.down] = down(r);
        blocks[4] = when_odd;
        blocks[5] = again;
        blocks[6] = .{ .signature = 0, .capture = .natural_cell, .body = &.{
            close(r.up, 1),
            if (seed & 1 != 0) call(2, 0) else .{ .copy = 0 },
            close(r.down, 1),
            close(7, 1),
            call(4, 5),
            .{ .read = 1 },
            pair(7, 6),
            .{ .observe = 8 },
        }, .result = 6 };
        blocks[7] = .{ .signature = 0, .capture = .natural_cell, .body = &.{
            .{ .read = 1 },
            .{ .is_zero = 2 },
            .{ .request = .{ .site = 0, .payload = 3, .repeatable = true } },
            close(8, 1),
            call(5, 4),
        }, .result = 4 };
        blocks[8] = .{
            .signature = 0,
            .capture = .natural_cell,
            .body = &.{no},
            .result = 2,
            .branch = .{ .when = 0, .target = r.up },
        };
        blocks[9] = toggle;
        blocks[10] = increment;
        break :blk blocks;
    };
}

fn observe(guest: *Dialog, fuel: *usize, value: u32, bit: bool) !void {
    const row = (try guest.pumpObserved(fuel)).observed.record;
    const expected: []const u32 = if (value == 0) &.{} else &.{value};
    try std.testing.expectEqualSlices(u32, expected, row.left().natural);
    try equal(bit, row.right().bit);
}

fn branches(trial: *const Trial, seed: u2) !void {
    for ([_]bool{ true, false }) |reply| {
        const guest = try trial.fork(alloc, reply, capacity);
        defer guest.deinit();
        var fuel: usize = 512;
        const inner = @as(u32, @intFromBool(reply)) + @intFromBool(seed & 1 == 0);
        const outer = inner + @intFromBool(seed & 2 == 0);
        try observe(guest, &fuel, inner, false);
        try observe(guest, &fuel, outer, outer % 2 == 0);
        try observe(guest, &fuel, outer + 2 - outer % 2, false);
        try equal(Dialog.Event{ .returned = false }, try guest.pumpObserved(&fuel));
    }
}

fn nested(program: *const Checked, seed: u2) !void {
    const cut = blk: {
        const guest = try Dialog.start(alloc, program, false, &names, capacity);
        defer guest.deinit();
        var fuel: usize = 128;
        const request = (try guest.pumpObserved(&fuel)).request;
        try equal(names[0], request.name);
        try equal(true, request.payload);
        const trial = try guest.capture(request);
        try branches(trial, seed);
        break :blk try trial.checkpoint(alloc, 4096);
    };
    defer cut.deinit();
    const image = program.runtime().?;
    const admitted = try p.check.context.admit(alloc, image.bytes, image.identity, .{});
    defer admitted.deinit();
    const restored = try Trial.restore(alloc, admitted, cut.bytes, cut.point, .{
        .capacity = capacity,
    });
    defer restored.deinit();
    try branches(restored.trial(), seed);
}

test "§8.1 and §9.1 nested guest callbacks preserve every pending pair across a cut" {
    inline for (.{ direct, indirect }) |r| {
        inline for (0..4) |seed| {
            const blocks = terms(r, seed);
            const program = try Checked.issueRuntime(alloc, source(&blocks), .{}, .{
                .promise = "two open calls",
                .rules = "literal",
                .observations = "inner return, toggle and reentry",
                .dependencies = "",
            }, 4096);
            defer program.deinit();
            try nested(program, seed);
        }
    }
}

const classify = p.compiler.context.classifyOffer;
const Limits = p.data.DerivationLimits;

test "§9.6 equivalent offers survive reordering, aliases and helper calls" {
    inline for (.{ direct, indirect }) |r| {
        const blocks = terms(r, 0);
        const program = try Checked.admit(alloc, source(&blocks), .{});
        defer program.deinit();
        var limits = Limits{};
        try equal(.up, try classify(program, r.up, &limits));
        try equal(.visit, try classify(program, r.visit, &limits));
        try equal(.down, try classify(program, r.down, &limits));
        try fails(error.Unsupported, classify(program, 0, &limits));
        try fails(error.Unsupported, classify(program, blocks.len, &limits));
    }
}

fn variant(blocks: []const d.Block, root: usize) !p.compiler.context.Offer {
    const program = try Checked.admit(alloc, source(blocks), .{});
    defer program.deinit();
    var limits = Limits{};
    return classify(program, root, &limits);
}

fn checkGuard(a: bool, b: bool, gate: d.Op, expected: bool) !void {
    const body = increment.body[0..3].* ++ [_]d.Op{
        .{ .literal = a }, no, .{ .literal = b }, gate,
    };
    var up = increment;
    up.body = &body;
    up.result = 8;
    const entry = d.Block{ .signature = 0, .body = &.{
        .zero, .{ .fresh = 1 }, close(1, 2), call(3, 0),
    }, .result = 4 };
    try checkResult(&.{ entry, up }, expected);
}

fn checkResult(blocks: []const d.Block, expected: bool) !void {
    const program = try Checked.admit(alloc, source(blocks), .{});
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    var fuel: usize = 128;
    try equal(Dialog.Progress{ .returned = expected }, try guest.pump(&fuel));
    var limits = Limits{};
    if (expected) {
        try fails(error.Unsupported, classify(program, 1, &limits));
    } else {
        try equal(.up, try classify(program, 1, &limits));
    }
}

fn transfer(guard: bool, result: bool, captured: bool) !void {
    const entry = d.Block{ .signature = 0, .body = &.{
        .zero, .{ .fresh = 1 }, close(1, 2), call(3, 0),
    }, .result = 4 };
    var up = increment;
    const body = increment.body[0..3].* ++ [_]d.Op{
        .{ .literal = captured }, .{ .literal = guard }, close(2, 5), call(7, 6),
    };
    up.body = &body;
    up.result = 8;
    const tail = [_]d.Op{.{ .literal = result }};
    const chooser = d.Block{
        .signature = 0,
        .capture = .bit,
        .body = &tail,
        .result = 2,
        .branch = .{ .when = 0, .target = 3 },
    };
    const combine = d.Block{ .signature = 0, .capture = .bit, .body = &.{
        .{ .xor_bits = .{ 0, 1 } },
    }, .result = 2 };
    const expected = if (guard and captured) !result else result;
    try checkResult(&.{ entry, up, chooser, combine }, expected);
}

test "§6.3 tail guard, result and capture vary independently across a pending call" {
    for (0..8) |bits| try transfer(bits & 1 != 0, bits & 2 != 0, bits & 4 != 0);
}

test "§6.3 execution and increment classification obey every Boolean guard row" {
    for (0..4) |row| {
        const a = row & 2 != 0;
        const b = row & 1 != 0;
        try checkGuard(a, b, .{ .literal = a }, row >= 2);
        try checkGuard(a, b, .{ .negate = 7 }, row == 0 or row == 2);
        try checkGuard(a, b, .{ .both = .{ 5, 7 } }, row == 3);
        try checkGuard(a, b, .{ .xor_bits = .{ 5, 7 } }, row == 1 or row == 2);
    }
}

fn reject(root: usize, index: usize, block: d.Block) !void {
    var blocks = terms(direct, 0);
    blocks[index] = block;
    try fails(error.Unsupported, variant(&blocks, root));
}

test "§9.6 the second reply may flow through a helper if the offer discards it" {
    var blocks = terms(direct, 0);
    blocks[5].result = 2;
    try equal(.visit, try variant(&blocks, direct.visit));
    blocks[direct.visit].result = 7;
    try fails(error.Unsupported, variant(&blocks, direct.visit));
}

test "§8.1 a stale read, a callback result or a hidden effect changes the offer" {
    var wrong_step = increment;
    wrong_step.body = &.{ .{ .read = 1 }, .{ .pred0 = 2 }, .{ .write = .{ 1, 3 } }, no };
    try reject(direct.up, direct.up, wrong_step);

    var guarded = increment;
    guarded.body = increment.body[0..4] ++ [_]d.Op{ .{ .is_zero = 2 }, .{ .negate = 6 } };
    for ([_]usize{ 6, 7 }) |predicate| {
        guarded.branch = .{ .when = predicate, .target = 10 };
        try reject(direct.up, direct.up, guarded);
    }

    var early = visit;
    early.body = &.{ no, .{ .read = 1 }, call(0, 2), .{ .odd = 3 }, close(4, 0), call(6, 5) };
    try reject(direct.visit, direct.visit, early);

    var visible = increment;
    visible.body = increment.body[0..4] ++ [_]d.Op{ pair(3, 5), .{ .observe = 6 } };
    try reject(direct.up, direct.up, visible);
    visible.body = increment.body[0..4] ++ [_]d.Op{.{ .fresh = 3 }};
    try reject(direct.up, direct.up, visible);

    var dependent = visit;
    dependent.result = 3;
    try reject(direct.visit, direct.visit, dependent);

    var wrong = again;
    wrong.body = &.{ .{ .negate = 0 }, call(1, 2) };
    try reject(direct.visit, 5, wrong);
    wrong.body = &.{ call(1, 0), call(1, 0) };
    try reject(direct.visit, 5, wrong);
    wrong.body = &.{ call(1, 0), .{ .request = .{ .site = 0, .payload = 0 } } };
    try reject(direct.visit, 5, wrong);

    const original = comptime down(direct);
    var stale = original;
    stale.body = original.body[0..6] ++ [_]d.Op{.{ .write = .{ 1, 4 } }};
    try reject(direct.down, direct.down, stale);

    var compensate = original;
    compensate.branch.?.when = 7;
    try reject(direct.down, direct.down, compensate);
    compensate.branch = null;
    const early_calls = comptime [_]d.Op{ close(8, 1), call(7, 3), call(0, 6) };
    compensate.body = original.body[0..5] ++ early_calls;
    try reject(direct.down, direct.down, compensate);
}

test "§9.6 an unfinished offer proof cannot classify a block" {
    const blocks = terms(indirect, 0);
    const program = try Checked.admit(alloc, source(&blocks), .{});
    defer program.deinit();
    var limits = Limits{};
    try equal(.visit, try classify(program, indirect.visit, &limits));
    const work = (Limits{}).max_work - limits.max_work;
    try equal(1 + 8 * (11 + 9), work);
    var lo: usize = 0;
    var hi: usize = (Limits{}).max_frontier_bytes;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        var trial = Limits{ .max_frontier_bytes = mid };
        if (classify(program, indirect.visit, &trial)) |_| {
            hi = mid;
        } else |err| {
            try equal(error.Exhausted, err);
            lo = mid;
        }
    }
    var exact = Limits{ .max_work = work, .max_edges = 11, .max_frontier_bytes = hi };
    try equal(.visit, try classify(program, indirect.visit, &exact));
    const cancelled = std.atomic.Value(bool).init(true);
    for ([_]Limits{
        .{ .max_work = work - 1 },
        .{ .max_edges = 10 },
        .{ .max_frontier_bytes = lo },
        .{ .expired = &cancelled },
    }) |budget| {
        var short = budget;
        try fails(error.Exhausted, classify(program, indirect.visit, &short));
    }
}

test "§9.6 symbolic frames and slots admit the last usable position" {
    var blocks: [34]d.Block = undefined;
    var bodies: [32][2]d.Op = undefined;
    blocks[0] = .{ .signature = 0, .body = &.{}, .result = 0 };
    for (blocks[1..33], &bodies, 1..) |*b, *ops, i| {
        ops.* = .{ close(i + 1, 1), call(2, 0) };
        b.* = .{ .signature = 0, .capture = .natural_cell, .body = ops, .result = 3 };
    }
    blocks[33] = increment;
    try equal(.up, try variant(&blocks, 2));
    try fails(error.Exhausted, variant(&blocks, 1));

    const body = increment.body[0..4].* ++ @as([251]d.Op, @splat(no));
    blocks[1] = increment;
    blocks[1].body = body[0..254];
    try equal(.up, try variant(&blocks, 1));
    blocks[1].body = &body;
    try fails(error.Exhausted, variant(&blocks, 1));
}

test "§9.6 symbolic captures have their own limit across repeated calls" {
    const repeated: [127]d.Op = @splat(close(2, 1));
    const tail = [_]d.Op{ close(2, 1), call(6, 0), call(6, 0), close(2, 1), close(2, 1) };
    const body = increment.body[0..4].* ++ tail;
    var blocks = [_]d.Block{
        .{ .signature = 0, .body = &.{}, .result = 0 },
        increment,
        .{ .signature = 0, .capture = .natural_cell, .body = &repeated, .result = 0 },
    };
    blocks[1].body = body[0..8];
    try equal(.up, try variant(&blocks, 1));
    blocks[1].body = &body;
    try fails(error.Exhausted, variant(&blocks, 1));
}

test "§9.6 tail transfers share one frame but still spend steps" {
    const blocks = try alloc.alloc(d.Block, 2047);
    defer alloc.free(blocks);
    blocks[0] = .{ .signature = 0, .body = &.{}, .result = 0 };
    for (blocks[1..2046], 1..) |*b, i| b.* = .{
        .signature = 0,
        .capture = .natural_cell,
        .body = &.{.{ .literal = true }},
        .result = 0,
        .branch = .{ .when = 2, .target = i + 1 },
    };
    const body = increment.body[0..4].* ++ [_]d.Op{ no, no };
    const last = &blocks[2046];
    last.* = increment;
    last.body = body[0..5];
    try equal(.up, try variant(blocks, 1));
    last.body = &body;
    try fails(error.Exhausted, variant(blocks, 1));
    blocks[1].branch.?.target = 1;
    try fails(error.Exhausted, variant(blocks, 1));
}

fn guardedTerms(
    comptime seed: u2,
    comptime root: usize,
    comptime gate: d.Op,
) [13]d.Block {
    return comptime blk: {
        const skip = d.Block{
            .signature = 0,
            .capture = .natural_cell,
            .body = &.{no},
            .result = 2,
            .branch = .{ .when = 0, .target = 12 },
        };
        var decrement = increment;
        decrement.body = &.{ .{ .read = 1 }, .{ .pred0 = 2 }, .{ .write = .{ 1, 3 } }, no };
        var blocks = terms(direct, seed) ++ [_]d.Block{ skip, decrement };
        const ops = [_]d.Op{
            .{ .read = 1 },
            .{ .is_zero = 2 },
            gate,
            close(11, 1),
            call(5, 4),
            no,
            call(0, 7),
        };
        blocks[root].body = if (root == direct.down)
            &ops
        else
            &(ops ++ [_]d.Op{ .{ .read = 1 }, .{ .odd = 9 }, close(4, 0), call(11, 10) });
        blocks[root].result = 7;
        break :blk blocks;
    };
}

test "§9.6 the callback sees the guarded value, including at zero" {
    inline for (.{ direct.down, direct.visit }) |root| {
        const gates = [_]d.Op{ .{ .negate = 3 }, .{ .copy = 3 }, no, .{ .literal = true } };
        inline for (gates, 0..) |g, i| {
            const blocks = guardedTerms(0, root, g);
            const decrements_positive = i == 0 or i == 3;
            if (decrements_positive != (root == direct.down)) {
                try fails(error.Unsupported, variant(&blocks, root));
            } else {
                const expected = if (root == direct.down) .down else .visit;
                try equal(expected, try variant(&blocks, root));
            }
        }
    }
}

test "§8.1 guarded offers preserve nested callbacks and compensation on restore" {
    inline for (.{ direct.down, direct.visit }) |root| {
        inline for (0..4) |seed| {
            const gate: d.Op = if (root == direct.down) .{ .negate = 3 } else .{ .copy = 3 };
            const blocks = guardedTerms(seed, root, gate);
            const program = try Checked.issueRuntime(alloc, source(&blocks), .{}, .{
                .promise = "two open calls",
                .rules = "guarded",
                .observations = "inner return, toggle and reentry",
                .dependencies = "",
            }, 4096);
            defer program.deinit();
            try nested(program, seed);
            var limits = Limits{};
            const expected = if (root == direct.down) .down else .visit;
            try equal(expected, try classify(program, root, &limits));
        }
    }
}
