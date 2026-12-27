const std = @import("std");
const p = @import("praxis");
const Stream = p.stream.Stream(2, 5);
const Late = p.run.context.Late;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;

fn handler(id: u8) Stream.Handler {
    var digits = id;
    var result: Stream.Handler = undefined;
    for (&result) |*row| {
        for (0..2) |control| {
            const digit = digits % 4;
            digits /= 4;
            const next = digit % 2;
            const matched = digit >= 2;
            row[control] = if (matched) next + 2 else next;
            row[control + 2] = if (matched) 4 else next + 2;
        }
        row[4] = 4;
    }
    return result;
}

fn checkStreamRow(
    stream: *const Stream.Table,
    ids: []const u8,
    paired: *std.array_hash_map.Auto(Stream.Summary, Late),
    visited: *std.StaticBitSet(2927),
    index: usize,
) !void {
    const summary = paired.keys()[index];
    const state = paired.values()[index];
    errdefer std.debug.print(
        "stream row {d}, late class {d}\n",
        .{ summary.class, state.cut.class },
    );
    try std.testing.expect(state.cut.class < 2927);
    visited.set(state.cut.class);
    for (ids) |id| {
        errdefer std.debug.print("selector {d}\n", .{id});
        const response = try stream.answer(
            summary,
            .{ .first = id, .second = id, .after = 0, .seed = 0 },
        );
        var trial = state;
        try equal(response == 4, try trial.finish(id));
    }
    for ([_]Late.Letter{ .a, .b }, 0..) |letter, symbol| {
        const next = try stream.push(summary, @intCast(symbol));
        var successor = state;
        try successor.push(letter);
        const entry = try paired.getOrPut(alloc, next);
        if (entry.found_existing) {
            try equal(entry.value_ptr.cut, successor.cut);
        } else {
            entry.value_ptr.* = successor;
        }
    }
}

test "§7.2 the oldest-first stream realizes every late selector and push on all reachable rows" {
    var ids: [256]u8 = undefined;
    var handlers: [256]Stream.Handler = undefined;
    for (&ids, &handlers, 0..) |*id, *entry, i| {
        id.* = @intCast(i);
        entry.* = handler(id.*);
    }
    const limits = p.stream.Limits{
        .max_coordinates = 1280,
        .max_classes = 4375,
        .max_work = 11_200_000,
    };
    var stream = try Stream.derive(alloc, &handlers, 0, .oldest_first, limits);
    defer stream.deinit();
    try equal(4375, stream.count());

    var budget = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLate(alloc, .{ .tables = &ids }, &budget);
    defer image.deinit();
    const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();

    var paired: std.array_hash_map.Auto(Stream.Summary, Late) = .empty;
    defer paired.deinit(alloc);
    try paired.ensureTotalCapacity(alloc, stream.count());
    try paired.putNoClobber(alloc, stream.initial(), Late.initial(plan));
    var visited: std.StaticBitSet(2927) = .empty;
    var i: usize = 0;
    while (i < paired.count()) : (i += 1) {
        try checkStreamRow(&stream, &ids, &paired, &visited, i);
    }
    try equal(stream.count(), paired.count());
    try equal(2927, visited.count());

    var left = stream.initial();
    var right = stream.initial();
    for ("aababbaabb", "aababbbbaa") |x, y| {
        left = try stream.push(left, x - 'a');
        right = try stream.push(right, y - 'a');
    }
    try std.testing.expect(left.class != right.class);
    try equal(paired.get(left).?.cut, paired.get(right).?.cut);
    try equal(872, paired.get(left).?.cut.class);
}

fn checkSignatures(machine: p.data.Machine, comptime suffixes: usize, expected: usize) !void {
    var distinct: std.AutoHashMapUnmanaged([suffixes][32]u8, void) = .empty;
    defer distinct.deinit(alloc);
    try distinct.ensureTotalCapacity(alloc, @intCast(machine.states.len - 1));
    const words = [_][]const u8{ "", "a", "b", "aa", "ab", "ba", "bb" };
    for (0..machine.states.len - 1) |i| {
        var answers: [suffixes][32]u8 = @splat(@splat(0));
        for (&answers, words[0..suffixes]) |*answer, word| {
            var state: u32 = @intCast(i);
            for (word) |c| state = (try machine.transition(state, c - 'a')).target;
            for (0..256) |j| {
                const edge = try machine.transition(state, @intCast(2 + j));
                if (edge.output == 2) answer[j / 8] |= @as(u8, 1) << @intCast(j % 8);
            }
        }
        try distinct.put(alloc, answers, {});
    }
    try equal(expected, distinct.count());
}

test "§§7.2, 7.4 the full late family reproduces the portable image, refinements and inert cuts" {
    var ids: [256]u8 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i);
    const source = p.law.context.Late{ .tables = &ids };
    var limits = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLate(alloc, source, &limits);
    defer image.deinit();
    const report = image.report;
    try equal(4376, report.raw_states);
    try equal(1_129_008, report.raw_states * 258);
    try equal(4, report.rounds);
    try equal(2928, report.states);
    try equal(755_424, report.edges);
    try equal(6_061_060, image.bytes.len);
    try equal(4 * (@sizeOf(p.quotient.Round) + 4376 * @sizeOf(u32)), report.proof_bytes);
    const eq = std.testing.expectEqualStrings;
    try eq(
        "fc2f2b35db0e3077da4ffba228c405144e1a7ca9fcb8a6f5be4d62c3b42de144",
        &std.fmt.bytesToHex(image.expected.binding, .lower),
    );
    try eq(
        "c55a69f301e07dd5e2dbadbd94c58a2fcef53a4c0c2095da3005162b8066d428",
        &std.fmt.bytesToHex(image.expected.digest, .lower),
    );
    const loaded = try p.check.admit(alloc, image.bytes, image.expected, .{});
    defer loaded.deinit();
    const machine = loaded.machine();
    try checkSignatures(machine, 1, 1541);
    try checkSignatures(machine, 3, 2635);
    try checkSignatures(machine, 7, 2927);

    const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    const examples = [_][]const u8{
        "",     "a",    "b",     "ab",         "ba",         "aabb",
        "abab", "aaaa", "aaaaa", "aababbaabb", "aababbbbaa",
    };
    for (examples, [_]u32{ 0, 1, 2, 4, 5, 18, 20, 15, 31, 872, 872 }) |word, expected| {
        var cut = Late.initial(plan);
        for (word) |letter| try cut.push(if (letter == 'a') .a else .b);
        var bytes: [126]u8 = undefined;
        const frozen = try cut.freeze(&bytes);
        try equal(126, frozen.len);
        if (expected == 18) {
            try eq(
                "cabb79ef9bab45f27713ef0d7c4772e2f6877118be9e9bd0520708179ec9e19f",
                &std.fmt.bytesToHex(frozen[16..48].*, .lower),
            );
        }
        try equal(expected, (try p.run.restore(loaded, frozen)).class);
        _ = try cut.finish(255);
        try equal(2927, cut.cut.class);
    }
}
