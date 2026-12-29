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

test "an installed reply type survives calls, transfers and successor selection" {
    var program = source;
    const sigs = source.signatures[0..3].* ++ [_]d.Signature{
        .{ .input = .bit, .output = .bit, .performs = true, .perform_result = .byte },
        .{ .input = .bit, .output = .byte },
    };
    program.signatures = &sigs;
    var changed = blocks ++ [_]d.Block{.{
        .signature = 4,
        .body = &.{.{ .byte = 1 }},
        .result = 1,
    }};
    program.blocks = &changed;
    changed[3].result = 0;
    for (1..4) |index| {
        for (changed[index..4]) |*block| block.signature = 3;
        try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
        changed[index].signature = 1;
    }
    var code = [_]d.Op{ entry[0], entry[1], .{ .close = .{ .block = 5 } }, entry[2] };
    changed[0].body = &code;
    changed[0].result = 4;
    (try Checked.admit(alloc, program, .{})).deinit();
    code[3].handle.successors = .{ .first = 3, .count = 1 };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
}

test "a computed bit reply must run under both the ambient and selected operation" {
    for ([_]d.ReplyKind{ .byte, .bit }) |ambient| {
        var scope = source.signatures[1];
        scope.requests = true;
        scope.perform_result = ambient;
        var receiver = scope;
        receiver.output = .byte;
        const outer_result: usize = @intFromBool(ambient == .byte);
        var code = [_]d.Op{
            .{ .close = .{ .block = 6 } },
            .{ .request = .{
                .site = 0,
                .payload = 0,
                .repeatable = true,
                .successor_target = .performer,
            } },
            .{ .byte = 4 },
        };
        const program = d.Program{
            .operations = 1,
            .signatures = &.{
                source.signatures[2],
                scope,
                .{ .input = .bit, .output = .bit, .performs = true, .perform_result = .byte },
                receiver,
                .{ .input = .bit, .output = if (ambient == .byte) .byte else .bit },
                source.signatures[0],
            },
            .blocks = &.{
                blocks[0],
                .{ .signature = 1, .body = &.{
                    .{ .close = .{ .block = 2 } },
                    .{ .close = .{ .block = 3 } },
                    .{ .handle = .{
                        .body = 1,
                        .argument = 0,
                        .clause = 2,
                        .successors = .{ .first = 2, .count = 1 },
                    } },
                }, .result = 3 },
                .{ .signature = 2, .body = &.{.{ .perform = 0 }}, .result = 0 },
                .{ .signature = 3, .body = &code, .result = 3 },
                .{ .signature = 4, .body = &.{.{ .byte = 7 }}, .result = outer_result },
                .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 0 },
                .{ .signature = 5, .body = &.{}, .result = 0 },
            },
        };
        (try Checked.admit(alloc, program, .{})).deinit();
        code[1].request.computation = 1;
        (try Checked.admit(alloc, program, .{})).deinit();
        code[0].close.block = 5;
        code[1].request.successor_target = .ambient;
        (try Checked.admit(alloc, program, .{})).deinit();
        code[1].request.successor_target = .performer;
        if (ambient == .byte) {
            (try Checked.admit(alloc, program, .{})).deinit();
        } else {
            var none = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
            code[0].close.block = 2;
            try fails(error.WrongSort, Checked.admit(none.allocator(), program, .{}));
            code[0].close.block = 5;
            try fails(error.WrongSort, Checked.admit(none.allocator(), program, .{}));
            try equal(false, none.has_induced_failure);
        }
    }
}

test "a byte cell keeps its write type through an alias" {
    var code = [_]d.Op{
        .{ .byte = 0 },
        .{ .fresh = 1 },
        .{ .copy = 2 },
        .{ .byte = 128 },
        .{ .write = .{ 3, 4 } },
        .{ .read = 2 },
        .{ .bit_at = .{ .value = 6, .index = 7 } },
    };
    const program = d.Program{
        .signatures = source.signatures[0..1],
        .blocks = &.{.{ .signature = 0, .body = &code, .result = 7 }},
    };
    const checked = try Checked.admit(alloc, program, .{});
    defer checked.deinit();
    code[4].write[1] = 0;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    const guest = try Guest.start(alloc, checked, false, .{ .cells = 1 });
    defer guest.deinit();
    var fuel: usize = 8;
    try equal(true, (try guest.pump(&fuel)).?);
    try equal(0, fuel);
}

test "overlap shares a reply kind but adjacent offers can differ" {
    const code = try alloc.alloc(d.Op, 478);
    defer alloc.free(code);
    const bit = d.Op{ .close = .{ .block = 1 } };
    const byte = d.Op{ .close = .{ .block = 2 } };
    @memset(code[0..140], bit);
    @memset(code[140..268], byte);
    @memset(code[268..462], .{ .literal = false });
    const install = d.Op{ .handle = .{ .body = 1, .argument = 0, .clause = 1 } };
    @memset(code[462..], install);
    for (code[462..475]) |*op| {
        op.handle.clause = 141;
        op.handle.successors = .{ .first = 141, .count = 128 };
    }
    const b = &code[475].handle;
    const c = &code[476].handle;
    b.successors = .{ .first = 1, .count = 80 };
    c.successors = .{ .first = 17, .count = 21 };
    code[477].handle.successors = .{ .first = 61, .count = 80 };
    const program = d.Program{
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .byte },
        },
        .blocks = &.{
            .{ .signature = 0, .body = code, .result = code.len },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .body = &.{.{ .byte = 0 }}, .result = 1 },
        },
    };
    (try Checked.admit(alloc, program, .{})).deinit();
    c.clause = 141;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    c.clause = 1;
    b.successors.?.count = 141;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    b.successors.?.count = 80;
    @memset(code[80..140], byte);
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    const tail = &code[477].handle;
    tail.clause = 141;
    tail.successors = .{ .first = 81, .count = 60 };
    (try Checked.admit(alloc, program, .{})).deinit();
    tail.successors = .{ .first = 80, .count = 61 };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    tail.clause = 1;
    tail.successors = .{ .first = 61, .count = 80 };
    @memset(code[80..140], bit);
    code[21] = byte;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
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

test "distant pairs sharing a copy chain still match every clause" {
    const n = 4096;
    const code = try alloc.alloc(d.Op, 2 * n + 260);
    defer alloc.free(code);
    code[0] = .{ .close = .{ .block = 1 } };
    for (1..n + 1) |i| code[i] = .{ .copy = i };
    @memset(code[n + 1 .. n + 66], .{ .copy = n + 1 });
    code[n + 66] = .{ .close = .{ .block = 2 } };
    @memset(code[n + 67 .. n + 260], .{ .literal = false });
    const handles = code[n + 260 ..];
    @memset(handles, .{ .handle = .{
        .body = 1,
        .argument = 0,
        .clause = 1,
        .successors = .{ .first = n + 1, .count = 2 },
    } });
    const program = d.Program{
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .byte },
        },
        .blocks = &.{
            .{ .signature = 0, .body = code, .result = code.len },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .body = &.{.{ .byte = 0 }}, .result = 1 },
        },
    };
    for ([_]usize{ 0, 64 }) |stride| {
        for (handles, 0..) |*op, i| op.handle.successors.?.first = n + 1 + stride * (i % 2);
        (try Checked.admit(alloc, program, .{})).deinit();
        handles[n - 1].handle.clause = n + 67;
        try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
        handles[n - 1].handle.clause = 1;
    }
}

test "distant pairs match alternating clauses through shared aliases" {
    const n = 1024;
    const c = n + 1;
    const code = try alloc.alloc(d.Op, 5 * n + 196);
    defer alloc.free(code);
    const bit = d.Op{ .close = .{ .block = 1 } };
    const byte = d.Op{ .close = .{ .block = 2 } };
    code[0] = bit;
    for (1..c) |i| code[i] = .{ .copy = i };
    code[c] = byte;
    @memset(code[c + 1 ..][0..n], .{ .copy = c });
    code[c + 63] = bit;
    const first = 2 * n + 3;
    const members = code[first - 1 ..][0 .. 2 * n];
    for (members, 0..) |*op, i| op.* = if (i % 4 < 2) bit else byte;
    @memset(code[4 * n + 2 ..][0..193], .{ .literal = false });
    const handles = code[4 * n + 195 ..][0..n];
    code[code.len - 1] = .{ .copy = c + 64 };
    const program = d.Program{
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .byte },
        },
        .blocks = &.{
            .{ .signature = 0, .body = code, .result = 0 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .body = &.{.{ .byte = 0 }}, .result = 1 },
        },
    };
    for ([_]bool{ false, true }) |alias| {
        for (handles, 0..) |*op, i| {
            const owner = if (alias) c + 3 + i else c;
            op.* = .{ .handle = .{
                .body = c,
                .argument = 0,
                .clause = if (i % 2 == 0) owner else c + 1,
                .successors = .{ .first = first + 2 * i, .count = 2 },
            } };
        }
        (try Checked.admit(alloc, program, .{})).deinit();
        handles[n - 1].handle.clause = c;
        try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    }
}
