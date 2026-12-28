const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle");
const Source = p.language.boolean.Source;
const t = std.testing;
const profiles = [_]p.language.Profile{ .inspect, .activate, .remove, .amend };

fn seal(bytes: []u8) void {
    std.mem.writeInt(u64, bytes[8..16], bytes.len - 48, .little);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(bytes[0..16]);
    h.update(bytes[48..]);
    h.final(bytes[16..48]);
}

fn fixture(comptime tags: []const u8, profile: u8, visible: u2) [63 + 2 * tags.len]u8 {
    var out: [63 + 2 * tags.len]u8 = @splat(0);
    @memcpy(out[0..4], "PRAX");
    out[4] = 1;
    out[6] = 1;
    out[48] = 1;
    out[50] = 1;
    out[52] = profile;
    out[54] = visible;
    std.mem.writeInt(u64, out[55..63], tags.len, .little);
    for (tags, 0..) |tag, i| out[63 + 2 * i] = tag;
    seal(&out);
    return out;
}

const xor = &[_]u8{ 1, 4, 1, 5, 7 };

fn compare(comptime tags: []const u8, term: p.language.Term) !void {
    for (profiles, 1..) |profile, number| {
        for ([_]u2{ 0, 1, 2, 3 }) |visible| {
            const bytes = fixture(tags, @intCast(number), visible);
            const source = try Source.init(term, .{ .profile = profile, .visible = visible });
            var buffer: [Source.max_size]u8 = undefined;
            try t.expectEqualSlices(u8, &bytes, try source.freeze(&buffer));
            const restored = try Source.restore(&bytes);
            try t.expectEqual(source.promise, restored.promise);
            try t.expectEqual(term, restored.term);
        }
    }
}

test "§12 C each Boolean profile exposes exactly its ordered typed tests and fixed keys" {
    for (profiles, [_]usize{ 0, 10, 14, 18 }) |profile, count| {
        const actions: []const p.host.Action = profile.tests();
        try t.expectEqual(count, actions.len);
        for (actions, 0..) |action, i| {
            const observed = switch (action) {
                inline else => |payload, tag| @unionInit(oracle.Action, @tagName(tag), payload),
            };
            try t.expectEqual(oracle.action(@intCast(i)), observed);
            try t.expectEqual(i, action.code());
            const key: ?u1 = switch (i) {
                0...3 => 0,
                4...5 => 1,
                else => null,
            };
            try t.expectEqual(key, action.key());
            try t.expect(if (i < 10) action.role() == .caller else action.role() == .amendment);
        }
    }
}

test "typed and inert Boolean sources agree on every opcode, event profile and visibility mask" {
    try compare(xor, p.language.Term.xor());
    const term = try p.language.Term.init(&.{ .zero, .one, .both, .negate, .reply, .either });
    try compare(&.{ 2, 3, 8, 6, 1, 9 }, term);
    const tags = [_]u8{2} ++ @as([63]u8, @splat(6));
    const ops = [_]p.language.Op{.zero} ++ @as([63]p.language.Op, @splat(.negate));
    try compare(&tags, try p.language.Term.init(&ops));
    try reject(&fixture(&(tags ++ [_]u8{6}), 4, 3));
}

fn reject(bytes: []const u8) !void {
    _ = Source.restore(bytes) catch return;
    return error.AcceptedInvalidSource;
}

test "a Boolean term cannot perform amendments or select visibility beyond the two replies" {
    const good = fixture(xor, 4, 3);
    try t.expectEqual(p.language.Term.xor(), (try Source.restore(&good)).term);
    for (10..18) |amendment| {
        var changed = good;
        changed[63] = @intCast(amendment);
        seal(&changed);
        try t.expectError(error.Unsupported, Source.restore(&changed));
    }
    var hidden = good;
    hidden[54] |= 1 << 2;
    seal(&hidden);
    try t.expectError(error.InvalidVisibility, Source.restore(&hidden));
}

test "source admission checks the whole envelope and the structure inside a fresh checksum" {
    const good = fixture(xor, 4, 3);
    for (0..good.len) |len| try reject(good[0..len]);
    var trailing = good ++ [_]u8{0};
    try reject(&trailing);
    seal(&trailing);
    try reject(&trailing);
    var changed = good;
    changed[54] = 1;
    try reject(&changed);
    const corruptions = [_][2]u8{
        .{ 0, 0 },  .{ 4, 2 },  .{ 6, 11 }, // magic, version, kind
        .{ 48, 2 }, .{ 50, 0 }, .{ 52, 0 },
        .{ 52, 5 }, .{ 54, 4 },
        .{ 55, 4 }, .{ 62, 128 }, // short and oversized counts
        .{ 63, 0 }, .{ 64, 1 }, // reserved and wide opcode
        .{ 63, 4 }, .{ 71, 2 }, // stack underflow and leftover inputs
    };
    for (corruptions) |edit| {
        changed = good;
        changed[edit[0]] = edit[1];
        seal(&changed);
        try reject(&changed);
    }
    const source = try Source.restore(&good);
    var out: [Source.max_size]u8 = @splat(0xa5);
    const before = out;
    try t.expectError(error.ShortOutput, source.freeze(out[0 .. good.len - 1]));
    try t.expectEqual(before, out);
    try t.expectError(error.InvalidTerm, Source.init(.{}, source.promise));
    var invalid = source;
    invalid.term.len = 0;
    try t.expectError(error.InvalidTerm, invalid.freeze(&out));
    try t.expectEqual(before, out);
}

test "§3.7 a reader can remove an atom and answer a late reply after dropping the producer" {
    var first: p.run.Entry = undefined;
    var other: p.run.Entry = undefined;
    const plan = blk: {
        var bytes = fixture(xor, 4, 3);
        const source = try Source.restore(&bytes);
        @memset(&bytes, 0);
        const port = try p.law.derive(source.term);
        try t.expectEqual([_]u8{ 9, 5, 10, 6 }, port.demands[1]);
        var product = try p.compiler.compile(t.allocator, source.term, source.promise, .{});
        defer product.deinit();
        const encoder = try product.encoder();
        first = try encoder.entry(1, 7);
        other = try encoder.entry(0, 5);
        const image = try p.check.encode(t.allocator, product.quotient.machine, product.binding);
        defer t.allocator.free(image);
        const admitted = try p.check.admit(t.allocator, image, encoder.identity, .{});
        @memset(image, 0);
        break :blk admitted;
    };
    defer plan.deinit();
    const start = try p.run.enter(plan, first);
    try t.expectEqual(10, (try p.run.view(plan, start)).view);
    const remove = try p.run.step(plan, start, 11);
    try t.expectEqual(5, remove.output);
    try t.expectEqual(2, (try p.run.view(plan, remove.cut)).view);
    const refused = try p.run.step(plan, remove.cut, 3);
    try t.expectEqual(p.run.Step{ .output = 2, .cut = remove.cut }, refused);
    const activate = try p.run.step(plan, remove.cut, 1);
    try t.expectEqual(1, activate.output);
    const reply = try p.run.step(plan, activate.cut, 5);
    try t.expectEqual(9, reply.output);
    try t.expectEqual(reply, try p.run.step(plan, reply.cut, 5));
    const alternate = try p.run.enter(plan, other);
    try t.expectEqual(1, (try p.run.view(plan, alternate)).view);
    try t.expectEqual(1, (try p.run.step(plan, alternate, 0)).output);
}
