const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Guest = p.run.context.Guest;
const testing = std.testing;
const alloc = testing.allocator;
const fails = testing.expectError;
const equal = testing.expectEqual;
const unary: d.Signature = .{ .input = .bit, .output = .bit };
const signatures = [_]d.Signature{ unary, .{ .input = .{ .function = 0 }, .output = .bit } };
const client = [_]d.Op{
    .{ .fresh = 0 },
    .{ .close = .{ .block = 1, .capture = 1 } },
    .{ .close = .{ .block = 3 } },
    .{ .call = .{ 3, 2 } },
    .{ .read = 1 },
    .{ .xor_bits = .{ 4, 5 } },
};
const blocks = [_]d.Block{
    .{ .signature = 0, .body = &client, .result = 6 },
    .{
        .signature = 0,
        .capture = .cell,
        .body = &.{ .{ .read = 1 }, .{ .negate = 2 }, .{ .write = .{ 1, 3 } } },
        .result = 3,
        .branch = .{ .when = 2, .target = 2 },
    },
    .{
        .signature = 0,
        .capture = .cell,
        .body = &.{
            .{ .read = 1 },
            .{ .negate = 2 },
            .{ .both = .{ 0, 2 } },
            .{ .xor_bits = .{ 3, 4 } },
        },
        .result = 5,
    },
    .{ .signature = 1, .body = &.{ .{ .literal = false }, .{ .call = .{ 0, 1 } } }, .result = 2 },
};
const source: d.Program = .{ .signatures = &signatures, .blocks = &blocks };

test "§6.1 check every reference and exit before execution, including unused blocks" {
    var program = source;
    var copy = blocks;
    program.blocks = &copy;
    program.entry = 1;
    try fails(error.InvalidEntry, Checked.admit(alloc, program, .{}));
    program.entry = 0;
    copy[1].branch.?.target = blocks.len;
    try fails(error.InvalidTarget, Checked.admit(alloc, program, .{}));
    copy[1].branch.?.target = 3;
    try fails(error.InvalidCapture, Checked.admit(alloc, program, .{}));
    copy[1].branch = null;
    copy[2].result = 1;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    copy[2].signature = signatures.len;
    try fails(error.InvalidSignature, Checked.admit(alloc, program, .{}));
    copy = blocks;
    copy[1].branch.?.when = 4; // write returns unit
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    copy = blocks;
    var body = client;
    copy[0].body = &body;
    body[1] = .{ .close = .{ .block = 1 } };
    try fails(error.InvalidCapture, Checked.admit(alloc, program, .{}));
    body[1] = .{ .close = .{ .block = 1, .capture = 0 } };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    body[1] = .{ .close = .{ .block = 1, .capture = 2 } };
    try fails(error.InvalidSlot, Checked.admit(alloc, program, .{}));
    body = client;
    body[3] = .{ .call = .{ 3, 3 } };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    var sigs = signatures;
    sigs[1].input = .{ .function = signatures.len };
    program.signatures = &sigs;
    try fails(error.InvalidSignature, Checked.admit(alloc, program, .{}));
}

const exact: p.run.context.Capacity = .{ .frames = 3, .values = 16, .closures = 2, .cells = 1 };

fn checkOwnership(a: std.mem.Allocator) !void {
    var body = client;
    var local = blocks;
    local[0].body = &body;
    const program = try Checked.admit(a, .{
        .signatures = &signatures,
        .blocks = &local,
    }, .{ .signatures = 2, .blocks = 4, .operations = 15 });
    defer program.deinit();
    body[0] = .{ .literal = false };
    local[0].result = 1;
    for ([_]bool{ false, true }) |bit| {
        const guest = try Guest.start(a, program, bit, exact);
        defer guest.deinit();
        var fuel: usize = 40;
        try equal(@as(?bool, bit), try guest.pump(&fuel));
        try equal(@as(usize, if (bit) 21 else 26), fuel);
    }
}

test "§6.2 admitted closures outlive source and allocation failures retain no state" {
    try testing.checkAllAllocationFailures(alloc, checkOwnership, .{});
}

test "§6.2 exhaust each bound independently and rerun the same program at capacity" {
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .signatures = 1 }));
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .blocks = 3 }));
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .operations = 14 }));
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    try fails(error.NoSpace, Guest.start(alloc, program, true, .{ .frames = 0 }));
    try fails(error.NoSpace, Guest.start(alloc, program, true, .{ .values = 6 }));
    inline for (.{ "frames", "values", "cells", "closures" }) |field| {
        var space = exact;
        @field(space, field) -= 1;
        const guest = try Guest.start(alloc, program, true, space);
        defer guest.deinit();
        var fuel: usize = 32;
        try fails(error.NoSpace, guest.pump(&fuel));
        const left = fuel;
        try fails(error.NoSpace, guest.pump(&fuel));
        try equal(left - 1, fuel);
        const neighbor = try Guest.start(alloc, program, true, exact);
        defer neighbor.deinit();
        fuel = 19;
        try equal(@as(?bool, true), try neighbor.pump(&fuel));
        try equal(0, fuel);
    }
}

test "a recursive argument type admits self-application without evaluating its body" {
    const f: d.Sort = .{ .function = 1 };
    const sigs = [_]d.Signature{ unary, .{
        .input = f,
        .output = .bit,
    }, .{ .input = f, .output = .bit } };
    const entry = [_]d.Op{ .{ .close = .{ .block = 1, .capture = 0 } }, .{ .call = .{ 1, 1 } } };
    var defs = [_]d.Block{
        .{ .signature = 0, .body = &entry, .result = 2 },
        .{ .signature = 2, .capture = .bit, .body = &.{.{ .negate = 1 }}, .result = 2 },
    };
    const input: d.Program = .{ .signatures = &sigs, .blocks = &defs };
    try fails(error.WrongSort, Checked.admit(alloc, input, .{}));
    defs[1].signature = 1;
    const checked = try Checked.admit(alloc, input, .{});
    defer checked.deinit();
    const guest = try Guest.start(alloc, checked, true, .{});
    defer guest.deinit();
    var fuel: usize = 3;
    try equal(@as(?bool, null), try guest.pump(&fuel));
    fuel = 2;
    try equal(@as(?bool, false), try guest.pump(&fuel));
    try equal(0, fuel);
}

test "§5 deinitialization releases each aligned private workspace in reverse order" {
    var data: [8192]u8 align(16) = undefined;
    var work: [8192]u8 align(16) = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&data);
    var session = std.heap.FixedBufferAllocator.init(&work);
    for (0..32) |_| {
        {
            const program = try Checked.admit(storage.allocator(), source, .{});
            defer program.deinit();
            const guest = try Guest.start(session.allocator(), program, true, exact);
            defer guest.deinit();
            var fuel: usize = 19;
            try equal(@as(?bool, true), try guest.pump(&fuel));
        }
        try equal(0, session.end_index);
        try equal(0, storage.end_index);
    }
}

test "§6.1 distant slots retain each call result and each level of indirection" {
    const n = 1024;
    var ops: [n]d.Op = @splat(.{ .copy = 0 });
    ops[0] = .{ .close = .{ .block = 1 } };
    ops[1] = .{ .call = .{ 1, 0 } };
    ops[2] = .{ .read = 2 };
    ops[3] = .{ .fresh = 3 };
    ops[4] = .{ .read = 4 };
    ops[5] = .{ .call = .{ 5, 0 } };
    ops[6] = .{ .fresh = 6 };
    ops[7] = .{ .read = 7 };
    for (ops[8..512], 8..) |*op, i| op.* = .{ .copy = i };
    ops[n - 5] = .{ .write = .{ 2, 5 } };
    ops[n - 4] = .{ .write = .{ 7, 512 } };
    ops[n - 3] = .{ .call = .{ 3, 6 } };
    ops[n - 2] = .{ .read = 7 };
    ops[n - 1] = .{ .both = .{ n - 1, n - 2 } };
    const product: d.Signature = .{ .input = .bit, .output = .{ .binding = 0 } };
    const guest: d.Program = .{
        .signatures = &.{ unary, product },
        .blocks = &.{
            .{ .signature = 0, .body = &ops, .result = n },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } }, .{ .fresh = 1 },
            }, .result = 2 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    };
    const checked = try Checked.admit(alloc, guest, .{});
    defer checked.deinit();
    for ([_]usize{ 1, 2, 3, 4, 5, 7, n, n + 1 }) |bad| {
        ops[n - 1] = .{ .both = .{ 512, bad } };
        const err = if (bad >= n) error.InvalidSlot else error.WrongSort;
        try fails(err, Checked.admit(alloc, guest, .{}));
    }
    const running = try Guest.start(alloc, checked, true, .{ .values = n + 4 });
    defer running.deinit();
    var budget: usize = n + 6;
    try equal(@as(?bool, true), try running.pump(&budget));
    try equal(0, budget);
}
