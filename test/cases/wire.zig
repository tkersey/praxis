const std = @import("std");
const praxis = @import("praxis");
const d = praxis.data;
const check = praxis.check;
const run = praxis.run;
const t = std.testing;

const model = d.Machine{
    .action_count = 2,
    .states = &.{
        .{ .sort = 0x1234, .view = 0xbeef0011 },
        .{ .sort = 7, .view = 5 },
    },
    .edges = &.{
        .{ .output = 0x10101010, .target = 1 },
        .{ .output = 2, .target = 0 },
        .{ .output = 3, .target = 0 },
        .{ .output = 0xabcdef01, .target = 1 },
    },
};

const binding: [32]u8 = @splat(0x7c);
const binding_hex = "7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c";
const digest_hex = "dbafdd58b367b482c2f94658655e7b50ca4cb57fb2b528990358e91beab9e46a";
const model_hex = "5052415801000b006000000000000000" ++ digest_hex ++
    "0100" ++ binding_hex ++ "0200020000000000000034121100efbe0700050000000400000000000000" ++
    "10101010010000000200000000000000030000000000000001efcdab01000000";
const cut_hex = "50524158010005004e00000000000000" ++
    "19789e0f0cd742bcafd48f0364dc9f98c791a34970d91ed98838f52331ef19b4" ++
    "0100" ++ binding_hex ++ "0b000100" ++ digest_hex ++ "3412010000000000";

fn fixture(comptime hex: []const u8) [hex.len / 2]u8 {
    return comptime blk: {
        var out: [hex.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid fixture hex");
        break :blk out;
    };
}

fn seal(bytes: []u8) void {
    std.mem.writeInt(u64, bytes[8..16], bytes.len - 48, .little);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(bytes[0..16]);
    h.update(bytes[48..]);
    h.final(bytes[16..48]);
}

test "PRAX runtime and cut agree with independent byte fixtures and detach from source" {
    const expected = try check.identity(model, binding);
    try t.expectEqual(fixture(digest_hex), expected.digest);
    const bytes = try check.encode(t.allocator, model, binding);
    defer t.allocator.free(bytes);
    try t.expectEqualSlices(u8, &fixture(model_hex), bytes);
    const plan = try check.admit(t.allocator, bytes, expected, .{});
    defer plan.deinit();
    @memset(bytes, 0);
    try t.expect(expected.eql(plan.identity()));
    try t.expectEqualDeep(model, plan.machine());
    try t.expectEqualSlices(
        u8,
        &fixture(model_hex),
        try check.encodeInto(plan.machine(), binding, bytes),
    );

    const first = try run.enter(plan, .{ .identity = expected, .class = 0 });
    var frozen: [run.cut_size]u8 = undefined;
    try t.expectEqualSlices(u8, &fixture(cut_hex), try run.freeze(plan, first, &frozen));
    try t.expectEqual(first, try run.restore(plan, &frozen));
    try t.expectEqualSlices(
        u8,
        &fixture(cut_hex),
        try run.freeze(plan, try run.restore(plan, &frozen), &frozen),
    );
    for (model.states, 0..) |state, i| {
        const cut = try run.enter(plan, .{ .identity = expected, .class = @intCast(i) });
        try t.expectEqual(state, try run.view(plan, cut));
        for (0..model.action_count) |action| {
            const edge = model.edges[i * model.action_count + action];
            const result = try run.step(plan, cut, @intCast(action));
            try t.expectEqual(edge.output, result.output);
            try t.expectEqual(
                try run.enter(plan, .{ .identity = expected, .class = edge.target }),
                result.cut,
            );
            try t.expectEqual(
                result.cut,
                try run.restore(plan, try run.freeze(plan, result.cut, &frozen)),
            );
        }
    }
}

fn rejected(bytes: []const u8, expected: check.Identity) !void {
    const plan = check.admit(t.allocator, bytes, expected, .{}) catch return;
    defer plan.deinit();
    return error.AcceptedMalformedRuntime;
}

test "reject all proper prefixes, trailing octets and one-bit changes" {
    const expected = try check.identity(model, binding);
    var bytes = fixture(model_hex) ++ [_]u8{0};
    var cut = fixture(cut_hex) ++ [_]u8{0};
    const plan = try check.admit(t.allocator, bytes[0 .. bytes.len - 1], expected, .{});
    defer plan.deinit();
    for (0..bytes.len - 1) |i| {
        try rejected(bytes[0..i], expected);
        if (i >= 48) {
            var prefix = bytes;
            seal(prefix[0..i]);
            try rejected(prefix[0..i], expected);
        }
        for (0..8) |bit| {
            bytes[i] ^= @as(u8, 1) << @intCast(bit);
            try rejected(bytes[0 .. bytes.len - 1], expected);
            bytes[i] ^= @as(u8, 1) << @intCast(bit);
        }
    }
    for (0..cut.len - 1) |i| {
        try t.expectError(error.Malformed, run.restore(plan, cut[0..i]));
        for (0..8) |bit| {
            cut[i] ^= @as(u8, 1) << @intCast(bit);
            if (run.restore(plan, cut[0 .. cut.len - 1])) |_| {
                return error.AcceptedMutation;
            } else |_| {}
            cut[i] ^= @as(u8, 1) << @intCast(bit);
        }
    }
    try t.expectError(error.Malformed, check.admit(t.allocator, &bytes, expected, .{}));
    seal(&bytes);
    try t.expectError(error.InvalidShape, check.admit(t.allocator, &bytes, expected, .{}));
    seal(&cut);
    try t.expectError(error.Malformed, run.restore(plan, &cut));
}

test "shape and external identity hold even with a recomputed envelope digest" {
    const expected = try check.identity(model, binding);
    const Mutation = struct { usize, u8, anyerror };
    for ([_]Mutation{
        .{ 4, 2, error.Unsupported },
        .{ 6, 5, error.WrongKind },
        .{ 48, 0, error.Unsupported },
        .{ 50, 8, error.WrongPlan },
        .{ 82, 0, error.InvalidShape },
        .{ 84, 0, error.EmptyMachine },
        .{ 91, 255, error.TooLarge },
        .{ 92, 0, error.WrongPlan },
        .{ 94, 0, error.WrongPlan },
        .{ 104, 5, error.InvalidShape },
        .{ 111, 255, error.InvalidShape },
        .{ 112, 0, error.WrongPlan },
        .{ 116, 0, error.WrongPlan },
        .{ 140, 2, error.InvalidClass },
    }) |mutation| {
        var bytes = fixture(model_hex);
        bytes[mutation[0]] = mutation[1];
        seal(&bytes);
        try t.expectError(mutation[2], check.admit(t.failing_allocator, &bytes, expected, .{}));
    }
    var wrong = expected;
    wrong.binding[0] ^= 1;
    try t.expectError(error.WrongPlan, check.admit(t.allocator, &fixture(model_hex), wrong, .{}));
    const plan = try check.admit(t.allocator, &fixture(model_hex), expected, .{});
    defer plan.deinit();
    for ([_]Mutation{
        .{ 48, 0, error.Unsupported },
        .{ 50, 0, error.WrongPlan },
        .{ 82, 5, error.WrongKind },
        .{ 84, 0, error.Unsupported },
        .{ 86, 0, error.WrongPlan },
        .{ 118, 0, error.WrongPhase },
        .{ 120, 0, error.Unsupported },
        .{ 122, 1, error.WrongPhase },
        .{ 125, 255, error.InvalidClass },
    }) |mutation| {
        var bytes = fixture(cut_hex);
        bytes[mutation[0]] = mutation[1];
        seal(&bytes);
        try t.expectError(mutation[2], run.restore(plan, &bytes));
    }
}

test "equal dimensions do not transfer a class between runtime identities" {
    const id = try check.identity(model, binding);
    const plan = try check.admit(t.allocator, &fixture(model_hex), id, .{});
    defer plan.deinit();
    const entry = run.Entry{ .identity = id, .class = 0 };
    const cut = try run.enter(plan, entry);
    var changed_edges = model.edges[0..4].*;
    changed_edges[3].output += 1;
    var changed_model = model;
    changed_model.edges = &changed_edges;
    for (
        [_]d.Machine{ model, changed_model },
        [_][32]u8{ @splat(0x42), binding },
    ) |table, promise| {
        const other_id = try check.identity(table, promise);
        const bytes = try check.encode(t.allocator, table, promise);
        defer t.allocator.free(bytes);
        try t.expectError(error.WrongPlan, check.admit(t.allocator, bytes, id, .{}));
        const other = try check.admit(t.allocator, bytes, other_id, .{});
        defer other.deinit();
        try t.expectError(error.WrongPlan, run.enter(other, entry));
        const fresh = try run.enter(other, .{ .identity = other_id, .class = 0 });
        try t.expectEqual(try run.view(plan, cut), try run.view(other, fresh));
        try t.expectError(error.WrongPlan, run.view(other, cut));
        try t.expectError(error.WrongPlan, run.step(other, cut, 0));
        var frozen: [run.cut_size]u8 = undefined;
        const prior = try run.freeze(plan, cut, &frozen);
        try t.expectError(error.WrongPlan, run.freeze(other, cut, &frozen));
        try t.expectError(error.WrongPlan, run.restore(other, prior));
        try t.expectEqual(cut, try run.restore(plan, prior));
    }
}

test "invalid models, short writes and overlapping table storage preserve prior bytes" {
    const size = try check.encodedSize(model);
    const sentinel: [model_hex.len / 2 + 1]u8 = @splat(0xa5);
    var out = sentinel;
    const id = try check.identity(model, binding);
    const plan = try check.admit(t.allocator, &fixture(model_hex), id, .{});
    defer plan.deinit();
    const cut = try run.enter(plan, .{ .identity = id, .class = 0 });
    for (0..size) |len| {
        try t.expectError(error.ShortOutput, check.encodeInto(model, binding, out[0..len]));
    }
    for (0..run.cut_size) |len| {
        try t.expectError(error.ShortOutput, run.freeze(plan, cut, out[0..len]));
    }
    var bad = model;
    bad.states = &.{};
    try t.expectError(error.EmptyMachine, check.encodeInto(bad, binding, &out));
    bad.states = model.states;
    bad.edges = model.edges[0..3];
    try t.expectError(error.InvalidShape, check.encodeInto(bad, binding, &out));
    bad.edges = &.{model.edges[0]};
    bad.states = model.states[0..1];
    bad.action_count = 1;
    try t.expectError(error.InvalidClass, check.encodeInto(bad, binding, &out));
    try t.expectError(error.InvalidClass, check.identity(bad, binding));
    try t.expectEqual(sentinel, out);
    try t.expectEqualSlices(u8, &fixture(model_hex), try check.encodeInto(model, binding, &out));
    try t.expectEqual(0xa5, out[size]);
    var rows: [32]d.State = @splat(model.states[0]);
    var alias = model;
    alias.states = rows[1..3];
    try t.expectError(error.Overlap, check.encodeInto(alias, binding, std.mem.sliceAsBytes(&rows)));
    for (rows) |row| try t.expectEqual(model.states[0], row);
}

test "empty action alphabet admits inspections and refuses invalid indices" {
    const inspect = d.Machine{ .action_count = 0, .states = model.states, .edges = &.{} };
    const bytes = try check.encode(t.allocator, inspect, binding);
    defer t.allocator.free(bytes);
    const id = try check.identity(inspect, binding);
    const plan = try check.admit(t.allocator, bytes, id, .{ .max_edges = 0 });
    defer plan.deinit();
    var cut = try run.enter(plan, .{ .identity = id, .class = 1 });
    try t.expectEqual(model.states[1], try run.view(plan, cut));
    try t.expectError(error.InvalidAction, run.step(plan, cut, 0));
    try t.expectError(error.InvalidClass, run.enter(plan, .{ .identity = id, .class = 2 }));
    cut.class = std.math.maxInt(u32);
    try t.expectError(error.InvalidClass, run.view(plan, cut));
    try t.expectError(error.InvalidClass, run.step(plan, cut, 0));
    var out: [run.cut_size]u8 = undefined;
    try t.expectError(error.InvalidClass, run.freeze(plan, cut, &out));
}

fn roundTrip(alloc: std.mem.Allocator) !void {
    const bytes = try check.encode(alloc, model, binding);
    defer alloc.free(bytes);
    const id = try check.identity(model, binding);
    const plan = try check.admit(alloc, bytes, id, .{
        .max_bytes = bytes.len,
        .max_states = model.states.len,
        .max_edges = model.edges.len,
    });
    defer plan.deinit();
    try t.expectEqualDeep(model, plan.machine());
}

test "reject over-budget runtimes before allocation and clean up partial allocations" {
    const bytes = fixture(model_hex);
    const id = try check.identity(model, binding);
    for ([_]check.Limits{
        .{ .max_bytes = bytes.len - 1 },
        .{ .max_states = model.states.len - 1 },
        .{ .max_edges = model.edges.len - 1 },
    }) |limits| {
        try t.expectError(
            error.LimitExceeded,
            check.admit(t.failing_allocator, &bytes, id, limits),
        );
    }
    var oversized = bytes;
    std.mem.writeInt(u64, oversized[84..92], std.math.maxInt(u32), .little);
    seal(&oversized);
    try t.expectError(error.TooLarge, check.admit(t.failing_allocator, &oversized, id, .{}));
    std.mem.writeInt(u16, oversized[82..84], 0, .little);
    seal(&oversized);
    const cause = if (@bitSizeOf(usize) == 32) error.TooLarge else error.LimitExceeded;
    try t.expectError(cause, check.admit(t.failing_allocator, &oversized, id, .{}));
    try t.checkAllAllocationFailures(t.allocator, roundTrip, .{});
}

test "fixed buffer reuse after releasing a checked plan" {
    var storage: [200]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    for (0..8) |prefix| {
        const live = try region.allocator().alloc(u8, prefix);
        defer region.allocator().free(live);
        @memset(live, 0xa5);
        for ([_]u16{ 2, 2, 0, 1, 2 }) |actions| {
            var table = model;
            table.action_count = actions;
            table.edges = table.edges[0 .. table.states.len * actions];
            const bytes = try check.encode(t.allocator, table, binding);
            defer t.allocator.free(bytes);
            const id = try check.identity(table, binding);
            const plan = try check.admit(region.allocator(), bytes, id, .{});
            try t.expectEqualDeep(table, plan.machine());
            plan.deinit();
            try t.expectEqual(prefix, region.end_index);
            for (live) |byte| try t.expectEqual(0xa5, byte);
        }
    }
}
