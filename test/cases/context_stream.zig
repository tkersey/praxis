const std = @import("std");
const p = @import("praxis");
const Stream = p.stream.Stream(2, 5);
const Late = p.run.context.Late;
const oracle = @import("oracle").late;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;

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

const Pattern = enum { sparse, even, odd };
const switch_max = 2;

fn compareStreams(length: usize, order: p.stream.Order, after: usize, pattern: Pattern) !u8 {
    errdefer std.debug.print("{d} events, {s}, after {d}, {s}\n", .{
        length, @tagName(order), after, @tagName(pattern),
    });
    const S = p.stream.Stream(2, 2);
    const handlers = [_]S.Handler{ .{ .{ 0, 1 }, .{ 0, 1 } }, .{ .{ 0, 1 }, .{ 1, 0 } } };
    const G = p.language.Generator(2);
    const consume = G.Call{ .consume = .{ 0, 1 } };
    const generator = G{ .body = switch (order) {
        .oldest_first => .{ .previous, consume },
        .newest_first => .{ consume, .previous },
    } };
    const observer = S.Observer{ .latest_switch = switch_max };
    const compact = try S.lower(alloc, generator, &handlers, observer, .{});
    defer compact.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const memory = arena.allocator();
    const retained = try S.lower(memory, generator, &handlers, observer, .{ .max_work = 0 });
    defer retained.deinit();
    const counted = try S.lower(memory, generator, &handlers, .{
        .latest_switch = switch_max,
        .visibility = .terminal_and_work,
    }, .{});
    defer counted.deinit();
    const window = order == .oldest_first;
    try equal(if (window) S.Representation.window else .table, compact.representation());
    try equal(.persistent, retained.representation());
    try equal(.persistent, counted.representation());
    const query = S.Query{ .first = 0, .second = 1, .after = after, .seed = 1 };
    var expected = query.seed;
    for (0..length) |i| {
        const bit: u8 = @intFromBool(switch (pattern) {
            .sparse => i % 13 == 0,
            .even => i % 2 == 0,
            .odd => i % 2 == 1,
        });
        const position = if (order == .oldest_first) i else length - 1 - i;
        if (position >= after) expected ^= bit;
        for ([_]*S.Session{ compact, retained, counted }) |session| try session.push(bit);
    }
    var invalid = query;
    invalid.after = switch_max + 1;
    const pending = if (window) @min(switch_max, length) else 0;
    for ([_]*S.Session{ compact, retained, counted }, [_]usize{ pending, length, length }) |s, n| {
        try reject(error.InvalidQuery, s.seal(invalid));
        try s.seal(query);
        if (n > 0) try equal(.pending, try s.reply(n - 1));
        const result = try s.reply(@min(n, 1));
        if (s == counted) {
            try equal(length, result.terminal_and_work.calls);
            try equal(expected, result.terminal_and_work.result);
        } else try equal(expected, result.terminal);
        try reject(error.WrongPhase, s.reply(1));
    }
    return expected;
}

test "§13.4 retained and specialized streams preserve order, switches and visible work" {
    const patterns = [_]Pattern{ .sparse, .even, .odd };
    for ([_]usize{ 0, 1, 2, 64, 65_536 }) |length| {
        for ([_]p.stream.Order{ .oldest_first, .newest_first }) |order| {
            var answers: [switch_max + 1][patterns.len]u8 = undefined;
            for (&answers, 0..) |*row, after| {
                for (row, patterns) |*answer, pattern| {
                    answer.* = try compareStreams(length, order, after, pattern);
                }
                for (answers[0..after], 0..) |previous, earlier| {
                    const same_switch = @min(earlier, length) == @min(after, length);
                    try equal(same_switch, std.mem.eql(u8, &previous, row));
                }
            }
        }
    }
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

fn checkSeparator(
    machine: p.data.Machine,
    plan: *const p.run.context.LatePlan,
    words: [2][]const u8,
    expected: ?struct { actions: []const u16, left: bool },
) !void {
    errdefer std.debug.print("left '{s}' right '{s}'\n", .{ words[0], words[1] });
    var cuts = [2]Late{ Late.initial(plan), Late.initial(plan) };
    for (&cuts, words) |*cut, word| {
        for (word) |letter| try cut.push(if (letter == 'a') .a else .b);
    }
    const left = cuts[0].cut.class;
    const right = cuts[1].cut.class;
    const empty = p.quotient.separate(alloc, machine, left, right, .{ .max_pairs = 0 });
    if (expected != null) try reject(error.Exhausted, empty) else try equal(null, try empty);
    const links = machine.states.len - 1;
    for ([_]usize{ links, links - 1 }) |pairs| {
        var limits = p.quotient.Limits{ .max_pairs = pairs };
        if (expected) |answer| limits.max_proof_bytes = answer.actions.len * @sizeOf(u16);
        const result = try p.quotient.separate(alloc, machine, left, right, limits);
        const answer = expected orelse {
            try std.testing.expect(result == null);
            continue;
        };
        var witness = result orelse return error.MissingWitness;
        defer witness.deinit();
        try std.testing.expectEqualSlices(u16, answer.actions, witness.actions);
        const last = witness.actions.len - 1;
        const table: u8 = @intCast(witness.actions[last] - 2);
        for (cuts, words, [_]bool{ answer.left, !answer.left }) |cut, word, accepted| {
            var trial = cut;
            var input: [12]u8 = undefined;
            @memcpy(input[0..word.len], word);
            for (witness.actions[0..last], word.len..) |action, i| {
                input[i] = "ab"[action];
                try trial.push(@fromBackingInt(action));
            }
            try equal(accepted, oracle.scan(2, table, input[0 .. word.len + last]).matches >= 2);
            try equal(accepted, try trial.finish(table));
        }
        limits.max_proof_bytes -= 1;
        try reject(error.Exhausted, p.quotient.separate(alloc, machine, left, right, limits));
    }
}

fn checkWitnesses(machine: p.data.Machine, plan: *const p.run.context.LatePlan) !void {
    inline for (.{ "", "a", "b" }) |suffix| {
        for (0..256) |j| {
            const table: u8 = @intCast(j);
            try equal(
                oracle.scan(2, table, "aaaa" ++ suffix).matches >= 2,
                oracle.scan(2, table, "aaaaa" ++ suffix).matches >= 2,
            );
        }
    }
    try checkSeparator(machine, plan, .{ "aabb", "abab" }, .{ .actions = &.{5}, .left = false });
    try checkSeparator(machine, plan, .{ "aaaa", "aaaaa" }, .{
        .actions = &.{ 1, 1, 35 },
        .left = true,
    });
    try checkSeparator(machine, plan, .{ "ab", "ba" }, .{ .actions = &.{37}, .left = false });
    try checkSeparator(machine, plan, .{ "aababbaabb", "aababbbbaa" }, null);
}

test "§§7.2, 7.4, 13.2 the full late family reproduces the image, cuts and shortest witnesses" {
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
    try checkWitnesses(machine, plan);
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
