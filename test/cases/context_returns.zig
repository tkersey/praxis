const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const control = @import("conventional").returns;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const alloc = std.testing.allocator;

const Code = enum(usize) {
    start,
    nest,
    prepare,
    install,
    up_if,
    increment,
    down,
    visit,
    again,
    repeat,
    toggle,
    parity,
    ask,
    blank,
    noop,
    choose,
    inspect,
    select,
    inside,
    pred,
};

fn closure(block: Code, capture: ?usize) d.Op {
    return .{ .close = .{ .block = @backingInt(block), .capture = capture } };
}

const Port = enum(usize) { nest, increment, ask, blank, inspect };
const names = [_]Dialog.Name{ @splat('n'), @splat('u'), @splat('a'), @splat('b'), @splat('i') };

fn request(site: Port) d.Op {
    return .{ .request = .{ .site = @backingInt(site), .payload = 0 } };
}

fn body(ops: []const d.Op, result: usize, condition: ?usize, target: Code) d.Block {
    return .{
        .signature = 0,
        .capture = .byte_cell,
        .body = ops,
        .result = result,
        .branch = if (condition) |when| .{ .when = when, .target = @backingInt(target) } else null,
    };
}

const callback = d.Sort{ .function = 0 };
const setup = [_]d.Block{
    .{ .signature = 0, .body = &.{
        .{ .byte = 0 }, .{ .fresh = 1 }, closure(.nest, 2), .{ .call = .{ 3, 0 } },
    }, .result = 4 },
    body(&.{request(.nest)}, 0, 2, .prepare),
    body(&.{
        request(.increment), closure(.up_if, 1), .{ .call = .{ 3, 2 } }, .{ .literal = true },
    }, 0, 5, .install),
    body(&.{
        closure(.nest, 1), closure(.down, 1), .{ .call = .{ 3, 2 } }, request(.ask),
    }, 4, 5, .choose),
    body(&.{}, 0, 0, .increment),
    body(&.{
        .{ .read = 1 }, .{ .byte = 1 }, .{ .add_bytes = .{ 2, 3 } }, .{ .write = .{ 1, 4 } },
    }, 0, null, .noop),
};

const calls = [_]d.Block{
    .{ .signature = 1, .capture = .byte_cell, .body = &.{
        .{ .read = 1 },
        closure(.pred, 1),
        .{ .call = .{ 3, 2 } },
        .{ .bit_at = .{ .value = 2, .index = 0 } },
        .{ .bit_at = .{ .value = 4, .index = 0 } },
        .{ .xor_bits = .{ 5, 6 } },
        .{ .negate = 7 },
        .{ .write = .{ 1, 4 } },
        .{ .literal = false },
        .{ .call = .{ 0, 10 } },
        closure(.up_if, 1),
        .{ .call = .{ 12, 8 } },
    }, .result = 11 },
    .{ .signature = 1, .capture = .byte_cell, .body = &.{
        .{ .literal = false },
        .{ .call = .{ 0, 2 } },
        .{ .read = 1 },
        .{ .bit_at = .{ .value = 4, .index = 0 } },
        closure(.again, 0),
        .{ .call = .{ 6, 5 } },
    }, .result = 7 },
    .{
        .signature = 0,
        .capture = callback,
        .body = &.{},
        .result = 0,
        .branch = .{ .when = 0, .target = @backingInt(Code.repeat) },
    },
    .{ .signature = 0, .capture = callback, .body = &.{.{ .call = .{ 1, 0 } }}, .result = 2 },
    .{ .signature = 0, .capture = .cell, .body = &.{
        .{ .read = 1 }, .{ .negate = 2 }, .{ .write = .{ 1, 3 } },
    }, .result = 3 },
};

const queries = [_]d.Block{
    body(&.{
        .{ .literal = false },
        .{ .fresh = 2 },
        closure(.toggle, 3),
        closure(.visit, 1),
        .{ .call = .{ 5, 4 } },
        .{ .read = 3 },
        .{ .negate = 7 },
    }, 8, null, .noop),
    body(&.{request(.blank)}, 0, 2, .blank),
    body(&.{
        closure(.noop, null), closure(.down, 1), .{ .call = .{ 3, 2 } }, .{ .literal = true },
    }, 0, 5, .ask),
    .{ .signature = 0, .body = &.{}, .result = 0 },
    body(&.{
        closure(.ask, 1),
        .{ .call = .{ 2, 0 } },
        closure(.parity, 1),
        closure(.select, 1),
        .{ .call = .{ 5, 4 } },
        .{ .call = .{ 6, 0 } },
    }, 7, null, .noop),
    body(&.{ closure(.parity, 1), closure(.down, 1), .{ .call = .{ 3, 2 } } }, 4, null, .noop),
    .{ .signature = 3, .capture = .byte_cell, .body = &.{
        .{ .literal = false }, .{ .request = .{ .site = @backingInt(Port.inspect), .payload = 2 } },
    }, .result = 0, .branch = .{ .when = 3, .target = @backingInt(Code.inside) } },
    .{ .signature = 3, .capture = .byte_cell, .body = &.{closure(.inspect, 1)}, .result = 2 },
};

fn predecessor(comptime n: u8) d.Block {
    const row = comptime blk: {
        var ops: [14]d.Op = undefined;
        ops[0] = .{ .read = 1 };
        ops[1] = .{ .literal = true };
        for (0..4) |i| {
            const k = 2 + 3 * i;
            ops[k] = .{ .bit_at = .{ .value = 2, .index = i } };
            ops[k + 1] = if (n >> i & 1 == 0) .{ .negate = k + 2 } else .{ .copy = k + 2 };
            ops[k + 2] = .{ .both = .{ k + 1, k + 3 } };
        }
        break :blk ops ++ [_]d.Op{ .{ .negate = 15 }, .{ .byte = n -| 1 } };
    };
    return .{
        .signature = 2,
        .capture = .byte_cell,
        .body = &row,
        .result = 17,
        .branch = if (n < 12) .{
            .when = 16,
            .target = @backingInt(Code.pred) + n + 1,
        } else null,
    };
}

const program = d.Program{
    .operations = names.len,
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{ .input = callback, .output = .bit, .requests = true },
        .{ .input = .byte, .output = .byte },
        .{ .input = callback, .output = callback, .requests = true },
    },
    .blocks = &blocks,
};

const blocks = blk: {
    @setEvalBranchQuota(10000);
    var pred: [13]d.Block = undefined;
    for (&pred, 0..) |*entry, n| entry.* = predecessor(n);
    break :blk setup ++ calls ++ queries ++ pred;
};

fn respond(guest: *Dialog, site: Port, bit: bool, fuel: *usize) !void {
    const q = (try guest.pump(fuel)).request;
    try equal(names[@backingInt(site)], q.name);
    try expect(try guest.reply(q, bit, fuel));
}

fn probe(checked: *const Checked, flags: u12, depth: u8, blanks: ?u8) !bool {
    var mem: [16384]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&mem);
    const guest = try Dialog.startLinear(space.allocator(), checked, false, &names, .{
        .frames = 32,
        .values = 360,
        .cells = 2,
        .closures = 128,
    });
    defer guest.deinit();
    var fuel: usize = 8192;
    for (0..12) |i| {
        try respond(guest, .nest, true, &fuel);
        try respond(guest, .increment, flags >> @intCast(11 - i) & 1 == 0, &fuel);
    }
    try respond(guest, .nest, false, &fuel);
    for (1..13) |i| {
        try respond(guest, .ask, i == depth, &fuel);
        if (i == depth) {
            for (0..blanks orelse 0) |_| try respond(guest, .blank, true, &fuel);
            try respond(guest, .blank, false, &fuel);
            try respond(guest, .inspect, blanks != null, &fuel);
        }
    }
    return (try guest.pump(&fuel)).returned;
}

test "§13.4 fresh guest calls distinguish every parity and intermediate observation" {
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    var count: usize = 0;
    for (0..4096) |word| {
        const flags: u12 = @intCast(word);
        for (1..13) |boundary| {
            const depth: u8 = @intCast(boundary);
            for (0..13) |question| {
                const blanks: ?u8 = if (question == 0) null else @intCast(question - 1);
                errdefer std.debug.print("word={} depth={} q={}\n", .{ word, depth, question });
                const actual = try probe(checked, flags, depth, blanks);
                try equal(try control.probe(flags, depth, blanks), actual);
                count += 1;
            }
        }
    }
    try equal(638_976, count);
}

const Layer = struct {
    ops: [8]d.Op,

    fn install(self: *Layer, i: usize, visible: bool) d.Block {
        const next = blocks.len + 2 * (i + 1);
        self.ops = .{
            if (i == 11) closure(.noop, null) else .{ .close = .{ .block = next, .capture = 1 } },
            closure(.down, 1),
            .{ .call = .{ 3, 2 } },
            closure(.increment, 1),
            .{ .request = .{ .site = @backingInt(Port.ask), .payload = 0, .computation = 5 } },
            closure(.parity, 1),
            .{ .call = .{ 7, 0 } },
            .{ .request = .{ .site = @backingInt(Port.inspect), .payload = 8 } },
        };
        const n: usize = if (visible) self.ops.len else 3;
        return body(self.ops[0..n], if (visible) 8 else 4, null, .noop);
    }
};

fn barrierProgram(mask: u12) !*const Checked {
    var list = blocks ++ @as([24]d.Block, undefined);
    var entry = setup[0].body[0..4].*;
    entry[2].close.block = blocks.len;
    list[0].body = &entry;
    var layers: [12]Layer = undefined;
    for (&layers, 0..) |*layer, i| {
        const index = blocks.len + 2 * i;
        list[index] = setup[@backingInt(Code.prepare)];
        list[index].branch.?.target = index + 1;
        const visible = mask >> @intCast(11 - i) & 1 != 0;
        list[index + 1] = layer.install(i, visible);
    }
    var source = program;
    source.blocks = &list;
    return Checked.admit(alloc, source, .{});
}

fn traceBarriers(checked: *const Checked, mask: u12, flags: u12, modify: bool) !u12 {
    const expected = try control.barriers(mask, flags, modify);
    const guest = try Dialog.startLinear(alloc, checked, false, &names, .{});
    defer guest.deinit();
    var fuel: usize = 8192;
    for (0..12) |i| {
        try respond(guest, .increment, flags >> @intCast(11 - i) & 1 == 0, &fuel);
    }
    var changed = false;
    var trace: u12 = 0;
    for (0..12) |i| {
        const bit = @as(u12, 1) << @intCast(i);
        if (mask & bit == 0) continue;
        const q = (try guest.pump(&fuel)).request;
        try equal(names[@backingInt(Port.ask)], q.name);
        if (modify and !changed) {
            try expect(try guest.replyWith(q, true, &fuel));
            changed = true;
        } else try expect(try guest.reply(q, false, &fuel));
        const answer = (try guest.pump(&fuel)).request;
        try equal(names[@backingInt(Port.inspect)], answer.name);
        try equal(expected.trace & bit != 0, answer.payload);
        if (answer.payload) trace |= bit;
        try expect(try guest.reply(answer, false, &fuel));
    }
    try equal(expected.final, (try guest.pump(&fuel)).returned);
    try equal(expected.trace, trace);
    return trace;
}

test "§13.4 every layout observes writes at the actual return boundaries" {
    for (0..2048) |layout| {
        const mask: u12 = @intCast(2048 + layout);
        const checked = try barrierProgram(mask);
        defer checked.deinit();
        const flags = mask ^ 0xa35;
        const control_trace = try traceBarriers(checked, mask, flags, false);
        const altered = try traceBarriers(checked, mask, flags, true);
        try equal(mask, altered ^ control_trace);
    }
}

fn cancelAt(checked: *const Checked, mask: u12, flags: u12, end: usize) !void {
    const Protected = p.run.context.Protected;
    const guest = try Protected.start(alloc, checked, false, &names, &.{}, 0, .{});
    var fuel: usize = 8192;
    for (0..12) |i| {
        const q = (try guest.pump(&fuel)).request;
        try equal(names[@backingInt(Port.increment)], q.name);
        const skip = flags >> @intCast(11 - i) & 1 == 0;
        try expect(try guest.respond(q, .{ .value = skip }, &fuel));
    }
    for (0..end + 1) |i| {
        const bit = @as(u12, 1) << @intCast(i);
        if (mask & bit == 0) continue;
        const q = (try guest.pump(&fuel)).request;
        try equal(names[@backingInt(Port.ask)], q.name);
        if (i == end) {
            const before = fuel;
            try guest.cancel(@intCast(end));
            try std.testing.expectError(
                error.NotWaiting,
                guest.respond(q, .{ .compute = true }, &fuel),
            );
            try expect(try guest.pump(&fuel) == .settled);
            try equal(before, fuel);
            try equal(end, guest.status().primary.?.cancelled);
            try guest.deinit();
            return;
        }
        try expect(try guest.respond(q, .{ .value = false }, &fuel));
        const answer = (try guest.pump(&fuel)).request;
        try equal(names[@backingInt(Port.inspect)], answer.name);
        const parity = @popCount(flags & (bit + (bit - 1))) % 2 != 0;
        try equal(parity, answer.payload);
        try expect(try guest.respond(answer, .{ .value = false }, &fuel));
    }
    return error.MissingBarrier;
}

test "§13.4 cancellation at every visible return closes the pending callback" {
    var count: usize = 0;
    for (0..2048) |layout| {
        const mask: u12 = @intCast(2048 + layout);
        const checked = try barrierProgram(mask);
        defer checked.deinit();
        const flags = mask ^ 0xa35;
        for (0..12) |i| {
            if (mask >> @intCast(i) & 1 == 0) continue;
            try cancelAt(checked, mask, flags, i);
            count += 1;
        }
    }
    try equal(13_312, count);
}

test "§13.4 revealing an interior return distinguishes equal final parities" {
    for (0..11) |i| {
        const bit = @as(u12, 1) << @intCast(i);
        const flags = bit | bit << 1;
        const later = try barrierProgram(2048);
        defer later.deinit();
        const expanded = try barrierProgram(2048 | bit);
        defer expanded.deinit();
        for ([_]u12{ 0, flags }) |word| {
            try equal(0, try traceBarriers(later, 2048, word, false));
            const visible = try traceBarriers(expanded, 2048 | bit, word, false);
            try equal(word & bit, visible);
        }
    }
}
