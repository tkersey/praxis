const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const names = [_]Dialog.Name{
    @splat('p'),
    @splat('P'),
    @splat('q'),
    @splat('Q'),
    @splat('O'),
    @splat('X'),
    @splat('Y'),
};

const suffix = [_]d.Op{
    .{ .request = .{ .site = 2, .payload = 0 } },
    .{ .request = .{ .site = 3, .payload = 0 } },
    .{ .close = .{ .block = 3 } },
    .{ .close = .{ .block = 5, .capture = 1 } },
    .{ .call = .{ 4, 2 } },
    .{ .call = .{ 5, 3 } },
} ++ report;
const report = blk: {
    var ops: [32]d.Op = undefined;
    for (0..16) |i| {
        ops[2 * i] = .{ .bit_at = .{ .value = 6 + i / 8, .index = @intCast(i % 8) } };
        ops[2 * i + 1] = .{ .request = .{ .site = 5 + i / 8, .payload = 8 + 2 * i } };
    }
    break :blk ops;
};

const source = d.Program{
    .replies = &.{ .byte, .byte, .bit, .bit, .bit, .bit, .bit },
    .signatures = &.{
        .{ .input = .bit, .output = .bit, .requests = true },
        .{
            .input = .bit,
            .output = .bit,
            .requests = true,
            .performs = true,
            .perform_result = .byte,
        },
        .{ .input = .bit, .output = .byte, .requests = true },
        .{ .input = .bit, .output = .byte, .performs = true, .perform_result = .byte },
        .{ .input = .byte, .output = .byte, .performs = true, .perform_result = .byte },
    },
    .blocks = &.{
        .{ .signature = 0, .body = &.{
            .{ .byte = 42 },
            .{ .request = .{ .site = 0, .payload = 0 } },
            .{ .add_bytes = .{ 1, 2 } },
            .{ .close = .{ .block = 2, .capture = 3 } },
            .{ .byte = 37 },
            .{ .fresh = 5 },
            .{ .request = .{ .site = 1, .payload = 0 } },
            .{ .add_bytes = .{ 5, 7 } },
            .{ .write = .{ 6, 8 } },
            .{ .close = .{ .block = 1, .capture = 6 } },
            .{ .handle = .{ .body = 10, .argument = 0, .clause = 4 } },
        }, .result = 11 },
        .{ .signature = 1, .capture = .byte_cell, .body = &suffix, .result = 0 },
        .{
            .signature = 2,
            .capture = .byte,
            .body = &.{.{ .request = .{ .site = 4, .payload = 0 } }},
            .result = 1,
        },
        .{
            .signature = 3,
            .body = &.{.{ .byte = 42 }},
            .result = 1,
            .branch = .{ .when = 0, .target = 4 },
        },
        .{ .signature = 4, .body = &.{ .{ .literal = true }, .{ .perform = 1 } }, .result = 2 },
        .{
            .signature = 3,
            .capture = .byte_cell,
            .body = &.{.{ .byte = 37 }},
            .result = 2,
            .branch = .{ .when = 0, .target = 6 },
        },
        .{ .signature = 4, .capture = .byte_cell, .body = &.{.{ .read = 1 }}, .result = 2 },
    },
};

const Table = struct { matches: u16 = 0, calls: u16 = 0 };

fn measure() !Table {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    var table = Table{};
    for (0..16) |i| {
        const prefix = i / 4;
        const choice = i % 4;
        const guest = try Dialog.start(alloc, program, false, &names, .{});
        defer guest.deinit();
        var fuel: usize = 128;
        const replies = [_]Dialog.Reply{
            .{ .byte = @intCast(prefix & 1) }, .{ .byte = @intCast(prefix >> 1) },
            .{ .value = choice & 1 != 0 },     .{ .value = choice & 2 != 0 },
        };
        for (replies, 0..) |reply, site| {
            const request = (try guest.pump(&fuel)).request;
            try equal(names[site], request.name);
            try std.testing.expectError(error.OneShot, guest.capture(request));
            try expect(try guest.respond(request, reply, &fuel));
        }
        const pair = @as(u16, 1) << @intCast(i);
        var actual = [_]u8{ 0, 0 };
        var n: usize = 0;
        while (n < 16) {
            const request = (try guest.pump(&fuel)).request;
            if (std.meta.eql(request.name, names[4])) {
                try expect(n == 0 and request.payload and table.calls & pair == 0);
                table.calls |= pair;
            } else {
                try equal(names[5 + n / 8], request.name);
                if (request.payload) actual[n / 8] |= @as(u8, 1) << @intCast(n % 8);
                n += 1;
            }
            try expect(try guest.reply(request, false, &fuel));
        }
        try equal(Dialog.Progress{ .returned = false }, try guest.pump(&fuel));
        try equal(choice & 1 != 0, table.calls & pair != 0);
        try equal(@as(u8, if (prefix & choice & 1 == 0) 42 else 43), actual[0]);
        try equal(@as(u8, if (prefix & choice & 2 == 0) 37 else 38), actual[1]);
        if (std.meta.eql(actual, [2]u8{ 42, 37 })) table.matches |= pair;
        try equal(prefix & choice == 0, table.matches & pair != 0);
    }
    return table;
}

fn product(rows: usize, columns: u16) u16 {
    var mask: u16 = 0;
    inline for (0..4) |row| {
        if (rows & (1 << row) != 0) mask |= columns << (4 * row);
    }
    return mask;
}

test "E1 linear suffix: nine pairs require all four maximal independent rectangles" {
    const matches = (try measure()).matches;
    try equal(9, @popCount(matches));
    const maximal = [_]u16{ product(1, 15), product(3, 5), product(5, 3), product(15, 1) };
    for (maximal) |tile| {
        try equal(4, @popCount(tile));
        try equal(tile, tile & matches);
        var others: u16 = 0;
        for (maximal) |other| {
            if (other != tile) others |= other;
        }
        try expect(others != matches);
    }
    for (1..16) |rows| {
        for (1..16) |columns| {
            const candidate = product(rows, @intCast(columns));
            if (candidate & matches != candidate) continue;
            for (maximal) |tile| {
                if (candidate & tile == candidate) break;
            } else return error.UncoveredProduct;
        }
    }
}

test "E1 stronger contract: an actual outer call rules out the all-literal suffix" {
    const table = try measure();
    const strong = table.matches & table.calls;
    try equal(3, @popCount(strong));
    try equal(0, strong & product(15, 1));
}
