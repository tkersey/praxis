const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Guest = p.run.context.Guest;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

const entry = [_]d.Op{
    .{ .close = .{ .block = 1 } },
    .{ .close = .{ .block = 4 } },
    .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
};
const blocks = [_]d.Block{
    .{ .signature = 0, .body = &entry, .result = 3 },
    .{
        .signature = 1,
        .body = &.{ .{ .close = .{ .block = 2 } }, .{ .call = .{ 1, 0 } } },
        .result = 2,
    },
    .{
        .signature = 1,
        .body = &.{.{ .literal = true }},
        .result = 0,
        .branch = .{ .when = 1, .target = 3 },
    },
    .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
    .{ .signature = 0, .body = &.{.{ .negate = 0 }}, .result = 1 },
};
const source = d.Program{
    .signatures = &.{
        .{ .input = .bit, .output = .bit },
        .{ .input = .bit, .output = .bit, .performs = true },
        .{ .input = .bit, .output = .bit, .requests = true },
    },
    .blocks = &blocks,
};

test "§6.1 only a body gains the local operation and no handler discharges an external request" {
    var code = entry;
    var changed = blocks;
    var program = source;
    program.blocks = &changed;
    for ([_]usize{ 0, 1, 2, 3, 4 }) |index| {
        changed = blocks;
        changed[index].signature = if (blocks[index].signature == 0) 1 else 0;
        try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    }
    for ([_]usize{ 1, 4 }) |index| {
        changed = blocks;
        changed[index].signature = 2;
        try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    }

    changed = blocks;
    changed[0].body = &code;
    code[2].handle.clause = 0;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    code[2].handle.clause = 2;
    code[2].handle.argument = 2;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
}

test "§6.3 every offered clause runs outside the installation and counts against admission" {
    var code = entry;
    var changed = blocks;
    changed[0].body = &code;
    var program = source;
    program.blocks = &changed;
    const h = &code[2].handle;
    h.successors = .{ .first = 0, .count = 1 };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    h.successors = .{ .first = 1, .count = 2 };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    h.successors = .{ .first = 2, .count = 2 };
    try fails(error.InvalidSlot, Checked.admit(alloc, program, .{}));
    h.successors = .{ .first = std.math.maxInt(usize), .count = 1 };
    try fails(error.InvalidSlot, Checked.admit(alloc, program, .{}));
    h.successors = .{ .first = 2, .count = std.math.maxInt(usize) };
    try fails(error.TooLarge, Checked.admit(alloc, program, .{}));
    h.successors = .{ .first = 2, .count = 1 };
    try fails(error.TooLarge, Checked.admit(alloc, program, .{ .operations = 8 }));
    const checked = try Checked.admit(alloc, program, .{ .operations = 9 });
    checked.deinit();
}

test "§6.2 one slot or frame short leaves perform pending and a full run succeeds" {
    const checked = try Checked.admit(alloc, source, .{});
    defer checked.deinit();
    for ([_]usize{ 3, 4, 4 }, [_]usize{ 11, 10, 11 }) |frames, values| {
        const guest = try Guest.start(alloc, checked, false, .{
            .closures = 3,
            .frames = frames,
            .values = values,
        });
        defer guest.deinit();
        var fuel: usize = 8;
        if (frames < 4 or values < 11) {
            try fails(error.NoSpace, guest.pump(&fuel));
            try equal(0, fuel);
            try equal(null, try guest.pump(&fuel));
            fuel = 1;
            try fails(error.NoSpace, guest.pump(&fuel));
        } else {
            try equal(null, try guest.pump(&fuel));
            fuel = 5;
            try equal(@as(?bool, true), try guest.pump(&fuel));
            try equal(0, fuel);
        }
    }
}

test "§6.3 overlapping offers share distant checks and pay for every occurrence" {
    const n = 384;
    const body = try alloc.alloc(d.Op, 1 + 3 * n + 192);
    defer alloc.free(body);
    body[0] = .{ .close = .{ .block = 1 } };
    for (1..1 + n) |i| body[i] = .{ .copy = i };
    const aliases = body[1 + n ..][0..n];
    @memset(aliases, .{ .copy = n + 1 });
    @memset(body[1 + 2 * n ..][0..192], .{ .literal = false });
    const handles = body[body.len - n ..];
    @memset(handles, .{ .handle = .{
        .body = 1,
        .argument = 0,
        .clause = 1,
        .successors = .{ .first = n + 2, .count = n },
    } });
    const program = d.Program{
        .signatures = source.signatures,
        .blocks = &.{
            .{ .signature = 0, .body = body, .result = body.len },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 2, .body = &.{}, .result = 0 },
        },
    };
    const cost = body.len + n * n;
    try fails(error.TooLarge, Checked.admit(alloc, program, .{ .operations = cost - 1 }));
    (try Checked.admit(alloc, program, .{ .operations = cost })).deinit();

    // Reorder, overlap and leave a hole. Only the hole may contain a bit.
    for (handles, 0..) |*op, i| {
        const offset: usize = switch (i % 4) {
            0 => 256,
            1 => 64,
            else => 0,
        };
        op.handle.successors = .{ .first = n + 2 + offset, .count = if (i % 4 == 2) 65 else 128 };
    }
    @memset(aliases[192..256], .{ .literal = true });
    (try Checked.admit(alloc, program, .{})).deinit();
    for ([_]usize{ 0, 64, 127, 128, 191, 256, n - 1 }) |i| {
        const prior = aliases[i];
        defer aliases[i] = prior;
        aliases[i] = .{ .literal = true };
        try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
        aliases[i] = .{ .close = .{ .block = 2 } };
        try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    }
}

test "§6.3 direct pairs stay checked after a shared distant list" {
    const n = 512;
    const body = try alloc.alloc(d.Op, 1 + 4 * n);
    defer alloc.free(body);
    const closure = d.Op{ .close = .{ .block = 1 } };
    body[0] = closure;
    for (1..n + 1) |i| body[i] = .{ .copy = i };
    @memset(body[n + 1 ..][0..n], .{ .copy = n + 1 });
    const pairs = body[2 * n + 1 ..][0..n];
    @memset(pairs, closure);
    const lists = body[3 * n + 1 ..];
    @memset(lists, .{ .handle = .{
        .body = 1,
        .argument = 0,
        .clause = 1,
        .successors = .{ .first = n + 2, .count = n },
    } });
    const program = d.Program{
        .signatures = source.signatures,
        .blocks = &.{
            .{ .signature = 0, .body = body, .result = body.len },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    };
    for ([_]bool{ false, true }) |reverse| {
        for (lists[n / 2 ..], 0..) |*op, i| {
            const offset = if (reverse) n - 2 - 2 * i else 2 * i;
            op.handle.successors = .{ .first = 2 * n + 2 + offset, .count = 2 };
        }
        (try Checked.admit(alloc, program, .{})).deinit();
        for ([_]usize{ 0, n / 2, n - 1 }) |index| {
            pairs[index] = .{ .literal = false };
            try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
            pairs[index] = closure;
        }
    }
}
