const std = @import("std");
const d = @import("praxis").data.context.calls;
const check = @import("praxis").check;
const Checked = check.context.CheckedProgram;
const t = std.testing;
const alloc = t.allocator;

const program: d.Program = .{
    .products = &.{
        .{ .left = .bit, .right = .name },
        .{ .left = .{ .record = 0 }, .right = .bit },
    },
    .signatures = &.{.{ .input = .names, .output = .bit, .requests = true }},
    .replies = &.{.names},
    .blocks = &.{.{
        .signature = 0,
        .body = &.{
            .{ .project = .{ .value = 0, .right = false } },
            .{ .project = .{ .value = 0, .right = true } },
            .{ .same_name = .{ 1, 2 } },
            .{ .request = .{ .site = 0, .payload = 3, .repeatable = true } },
            .{ .project = .{ .value = 4, .right = true } },
            .{ .pick_name = .{ .condition = 3, .yes = 5, .no = 2 } },
            .{ .pair = .{ .product = 0, .left = 3, .right = 6 } },
            .{ .pair = .{ .product = 1, .left = 7, .right = 3 } },
            .{ .observe = 8 },
            .{ .project = .{ .value = 8, .right = true } },
        },
        .result = 10,
    }},
};
const contract: Checked.Contract = .{
    .promise = "P",
    .rules = "R",
    .observations = "O",
    .dependencies = "D",
};
const zero: [8]u8 = @splat(0);
const one = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0 };
const products = [_]u8{ 2, 0, 0, 0, 0, 0, 0, 0 } ++
    [_]u8{ 2, 0, 8, 0 } ++ [_]u8{ 10, 0, 0, 0, 0, 0, 2, 0 };
const interfaces = one ++ [_]u8{ 9, 0, 2, 0, 1, 0, 1, 0 } ++ one ++ [_]u8{ 3, 0 };
const blocks = one ++ [_]u8{ 0, 0, 0, 0, 0 } ++ [_]u8{ 10, 0, 0, 0, 0, 0, 0, 0 } ++
    [_]u8{ 21, 0, 0, 0, 0, 0, 0 } ++
    [_]u8{ 21, 0, 0, 0, 0, 0, 1 } ++
    [_]u8{ 18, 0, 1, 0, 0, 0, 2, 0, 0, 0 } ++
    [_]u8{ 16, 0, 0, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0 } ++
    [_]u8{ 21, 0, 4, 0, 0, 0, 1 } ++
    [_]u8{ 19, 0, 3, 0, 0, 0, 5, 0, 0, 0, 2, 0, 0, 0 } ++
    [_]u8{ 20, 0, 0, 0, 0, 0, 3, 0, 0, 0, 6, 0, 0, 0 } ++
    [_]u8{ 20, 0, 1, 0, 0, 0, 7, 0, 0, 0, 3, 0, 0, 0 } ++
    [_]u8{ 22, 0, 8, 0, 0, 0 } ++
    [_]u8{ 21, 0, 8, 0, 0, 0, 1 } ++ [_]u8{ 10, 0, 0, 0, 0 };
const entry = [_]u8{ 0, 0, 0, 0 };

fn digest(prefix: []const u8, body: []const u8) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(prefix);
    hash.update(body);
    return hash.finalResult();
}

fn fixture() [358]u8 {
    const source = [_]u8{ 2, 0 } ++ interfaces ++ blocks ++ entry ++ [_]u8{ 1, 0 } ++ products;
    const binding = digest("Praxis/Open/1\x00", &([_]u8{ 179, 0, 0, 0, 0, 0, 0, 0 } ++ source ++
        one ++ "P".* ++ one ++ "R".* ++ one ++ "O".* ++ one ++ "D".*));
    const rules = digest("PRAX\x01\x00\x18\x00\x03\x00\x00\x00\x00\x00\x00\x00", "\x02\x00R");
    const body = [_]u8{ 2, 0 } ++ binding ++ [_]u8{ 24, 0, 1, 0, 2, 0 } ++ rules ++ products ++
        interfaces ++ zero ++ blocks ++ zero ++ one ++ [_]u8{ 1, 0 } ++ one ++ entry ++ zero ++
        one ++ "D".* ++ one ++ entry;
    const header = "PRAX".* ++ [_]u8{ 1, 0, 11, 0, 54, 1, 0, 0, 0, 0, 0, 0 };
    return header ++ digest(&header, &body) ++ body;
}

fn identity(bytes: []const u8) check.Identity {
    return .{ .binding = bytes[50..82].*, .digest = bytes[16..48].* };
}

test "§10.2 opaque names and nominal products match independent source and runtime bytes" {
    var bytes = fixture();
    const id = identity(&bytes);
    const issued = try Checked.issueRuntime(alloc, program, .{}, contract, bytes.len);
    defer issued.deinit();
    try t.expectEqual(id.binding, issued.binding().?);
    try t.expectEqualSlices(u8, &bytes, issued.runtime().?.bytes);
    const loaded = try check.context.admit(alloc, &bytes, id, .{});
    defer loaded.deinit();
    @memset(&bytes, 0);
    for (program.products, 0..) |product, i| {
        try t.expectEqualDeep(product, loaded.product(i).?);
    }
    try t.expectEqual(null, loaded.product(program.products.len));
    try t.expectEqualDeep(program.blocks[0], loaded.block(0).?);
    try loaded.verifyRuntime(&fixture(), id);
}

test "§10.2 rehashed product errors fail without consuming caller storage" {
    const bytes = fixture();
    var storage: [4096]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const a = fixed.allocator();
    const live = try a.create(u8);
    live.* = 91;
    const Change = struct { usize, u8, anyerror };
    for ([_]Change{
        .{ 128, 4, error.InvalidProduct },
        .{ 128, 99, error.Unsupported },
        .{ 134, 1, error.InvalidProduct },
        .{ 134, 2, error.InvalidProduct },
        .{ 130, 9, error.WrongSort },
        .{ 164, 2, error.WrongSort },
        .{ 201, 2, error.Malformed },
        .{ 211, 0, error.WrongSort },
        .{ 241, 1, error.WrongSort },
        .{ 255, 2, error.InvalidProduct },
        .{ 259, 6, error.WrongSort },
        .{ 273, 6, error.WrongSort },
        .{ 283, 3, error.WrongSort },
        .{ 293, 0, error.WrongSort },
    }) |change| {
        var bad = bytes;
        bad[change[0]] = change[1];
        bad[16..48].* = digest(bad[0..16], bad[48..]);
        try t.expectError(change[2], check.context.admit(a, &bad, identity(&bad), .{}));
        try t.expectEqual(1, fixed.end_index);
        try t.expectEqual(91, live.*);
    }
}

test "§10.2 bound and validate unused field declarations before loading instructions" {
    const limits = check.context.Limits{ .products = 1 };
    try t.expectError(error.TooLarge, Checked.admit(alloc, program, limits));
    const bytes = fixture();
    try t.expectError(error.TooLarge, check.context.admit(alloc, &bytes, identity(&bytes), limits));

    var source = program;
    var fields = program.products[0..2].* ++ [_]d.Product{.{ .left = .unit, .right = .names }};
    source.products = &fields;
    const altered = try Checked.admitBound(alloc, source, .{}, contract);
    defer altered.deinit();
    try t.expect(!std.mem.eql(u8, &altered.binding().?, &identity(&bytes).binding));
    for ([_]d.Sort{
        .cell,            .byte_cell, .{ .function = 0 }, .{ .binding = 0 }, .{ .record = 2 },
        .{ .record = 3 },
    }) |sort| {
        fields[2].left = sort;
        try t.expectError(error.InvalidProduct, Checked.admit(alloc, source, .{}));
    }
}

test "§10.2 unused instructions still require typed and initialized operands" {
    var source = program;
    var block = program.blocks[0];
    var ops = block.body[0..10].*;
    block.body = &ops;
    source.blocks = (&block)[0..1];
    for ([_]d.Op{
        .{ .require_true = 2 },
        .{ .observe = 6 },
        .{ .project = .{ .value = 6, .right = true } },
        .{ .same_name = .{ 1, 0 } },
        .{ .pick_name = .{ .condition = 3, .yes = 0, .no = 6 } },
        .{ .fresh = 7 },
    }) |op| {
        ops[8] = op;
        try t.expectError(error.WrongSort, Checked.admit(alloc, source, .{}));
    }
    ops[8] = .{ .project = .{ .value = 9, .right = true } };
    try t.expectError(error.InvalidSlot, Checked.admit(alloc, source, .{}));
}

test "§10.2 distant copies retain each field along a deep projection path" {
    const depth = 129;
    var fields: [depth]d.Product = undefined;
    var ops: [2 * depth + 193]d.Op = @splat(.{ .literal = false });
    var expected: [1 + ops.len]d.Sort = @splat(.bit);
    expected[0] = .{ .record = depth - 1 };
    for (&fields, 0..) |*field, i| {
        const next: d.Sort = if (i == 0) .bit else .{ .record = i - 1 };
        const right = i % 3 == 0;
        field.* = if (right)
            .{ .left = .byte, .right = next }
        else
            .{ .left = next, .right = .byte };
        const slot = 2 * (depth - 1 - i);
        ops[slot] = .{ .project = .{ .value = slot, .right = right } };
        ops[slot + 1] = .{ .copy = slot + 1 };
        expected[slot + 1] = next;
        expected[slot + 2] = next;
    }
    const source: d.Program = .{
        .products = &fields,
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = expected[0], .output = .bit },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .body = &ops, .result = 2 * depth },
        },
    };
    const checked = try Checked.admit(alloc, source, .{});
    defer checked.deinit();
    const issued = try Checked.issueRuntime(alloc, source, .{}, contract, 8192);
    defer issued.deinit();
    const image = issued.runtime().?;
    const loaded = try check.context.admit(alloc, image.bytes, image.identity, .{});
    defer loaded.deinit();

    fields[0].right = .byte;
    try t.expectError(error.WrongSort, Checked.admit(t.failing_allocator, source, .{}));
    const bad = try alloc.dupe(u8, image.bytes);
    defer alloc.free(bad);
    try t.expectEqualSlices(u8, &.{ 3, 0, 2, 0 }, bad[128..132]);
    bad[130] = 3;
    bad[16..48].* = digest(bad[0..16], bad[48..]);
    try t.expectError(
        error.WrongSort,
        check.context.admit(t.failing_allocator, bad, identity(bad), .{}),
    );

    for ([_]*const Checked{ checked, issued, loaded }) |saved| {
        var actual: [expected.len]d.Sort = @splat(.unit);
        try saved.slotSorts(1, &actual);
        try t.expectEqualDeep(&expected, &actual);
    }
}
