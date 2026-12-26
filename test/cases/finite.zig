const std = @import("std");
const f = @import("praxis").finite;
const e = @import("praxis").evidence;
const oracle = @import("oracle");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const deep = std.testing.expectEqualDeep;
const fails = std.testing.expectError;

const bits: f.Carrier = .{ .id = 1, .size = 2 };
const endo: f.Hom = .{ .from = bits, .to = bits };
const ids = [_]u8{ 0, 1, 2, 3 };

fn family(mask: u64) f.Family {
    return .{ .hom = endo, .mask = mask };
}

fn problem(p: u64, q: u64, s: u64) f.Problem {
    return .{ .prefix = family(p), .suffix = family(q), .goal = family(s) };
}

fn bit(i: u8) u8 {
    return @as(u8, 1) << @intCast(i);
}

test "K lexicographic vectors and composition order" {
    const table = try f.Composition.init(endo, endo);
    const expected = [4][4]u8{
        .{ 0, 0, 0, 0 },
        .{ 0, 1, 2, 3 },
        .{ 3, 2, 1, 0 },
        .{ 3, 3, 3, 3 },
    };
    for (ids) |outer| {
        for (0..2) |i| try equal(oracle.vectors[outer][i], try endo.apply(outer, @intCast(i)));
        for (ids) |inner| {
            const actual = try table.compose(family(bit(outer)), family(bit(inner)));
            try equal(bit(oracle.compose(outer, inner)), actual.mask);
            try equal(bit(expected[outer][inner]), actual.mask);
        }
    }
    const left = try table.compose(family(1), family(1));
    const right = try table.compose(family(2), family(1));
    try deep(left, right);
    try equal(0, (try table.compose(family(1 & 2), family(1))).mask);
}

test "K all 65536 adjunctions including vacuity and both elimination orders" {
    const table = try f.Composition.init(endo, endo);
    var checks: usize = 0;
    for (0..16) |p| {
        for (0..16) |q| {
            for (0..16) |s| {
                const task = problem(p, q, s);
                const expected = oracle.residual(@intCast(p), @intCast(q), @intCast(s));
                const first = try task.eliminate(.prefix_first);
                const second = try task.eliminate(.suffix_first);
                var search = try task.start(null, .{});
                try deep(family(expected), try search.advance(.{}));
                try deep(family(expected), first);
                try deep(first, second);
                try deep(first, (try task.independent()).family);
                for (0..16) |x| {
                    const xp = try table.compose(family(x), task.prefix);
                    const qxp = try table.compose(task.suffix, xp);
                    const qx = try table.compose(task.suffix, family(x));
                    try deep(qxp, try table.compose(qx, task.prefix));
                    try equal(try qxp.subset(task.goal), try family(x).subset(first));
                    checks += 1;
                }
            }
        }
    }
    try equal(65536, checks);
}

test "K nominally distinct homs, typed intermediates and unsupported decomposition" {
    const a: f.Carrier = .{ .id = 1, .size = 3 };
    const b: f.Carrier = .{ .id = 2, .size = 2 };
    const c: f.Carrier = .{ .id = 3, .size = 3 };
    const d: f.Carrier = .{ .id = 4, .size = 2 };
    const cross: f.Problem = .{
        .prefix = try .init(.{ .from = a, .to = b }, bit(2)),
        .suffix = try .init(.{ .from = c, .to = d }, bit(5)),
        .goal = try .init(.{ .from = a, .to = d }, bit(2)),
    };
    const expected = try f.Family.init(.{ .from = b, .to = c }, bit(3) | bit(5));
    try deep(expected, try cross.eliminate(.prefix_first));
    try deep(expected, try cross.eliminate(.suffix_first));
    const answer = try cross.independent();
    try deep(expected, answer.family);
    try equal(f.Order.prefix_first, answer.decomposition.?);
    var search = try cross.start(null, .{});
    try deep(expected, try search.advance(.{}));
    var wrong = cross;
    wrong.goal.hom.to = b;
    try fails(error.IndexMismatch, wrong.independent());
    try fails(error.IndexMismatch, f.Composition.init(cross.prefix.hom, endo));
    try fails(error.IndexMismatch, wrong.goal.subset(cross.goal));
    const reverse: f.Problem = .{
        .prefix = expected,
        .suffix = try .init(.{ .from = d, .to = a }, 1),
        .goal = try .init(.{ .from = b, .to = a }, 1),
    };
    try equal(f.Order.suffix_first, (try reverse.independent()).decomposition.?);

    const unit: f.Carrier = .{ .id = 5, .size = 1 };
    const six: f.Carrier = .{ .id = 6, .size = 6 };
    const wide: f.Problem = .{
        .prefix = try .init(.{ .from = six, .to = unit }, 1),
        .suffix = try .init(.{ .from = c, .to = unit }, 1),
        .goal = try .init(.{ .from = six, .to = unit }, 1),
    };
    try fails(error.UnsupportedHom, wide.eliminate(.suffix_first));
    const direct = try wide.independent();
    try expect(direct.decomposition == null);
    try equal(7, direct.family.mask);
    try deep(direct.family, try wide.eliminate(.prefix_first));
}

test "K empty carrier, singleton, invalid IDs and out of profile sizes" {
    const empty: f.Carrier = .{ .id = 99, .size = 0 };
    const none: f.Hom = .{ .from = bits, .to = empty };
    const singleton: f.Hom = .{ .from = empty, .to = empty };
    try equal(0, try none.count());
    try equal(1, try singleton.count());
    const sole = try f.Family.init(singleton, 1);
    const task: f.Problem = .{ .prefix = sole, .suffix = sole, .goal = sole };
    var cursor = try task.start(&.{.{ .prefix = 0, .suffix = 0 }}, .{ .tuples = 1, .work = 1 });
    try deep(sole, try cursor.advance(.{ .tuples = 1, .work = 0 }));
    try fails(error.InvalidArrow, f.Family.init(none, 1));
    try fails(error.InvalidInput, singleton.apply(0, 0));
    try fails(error.InvalidArrow, endo.apply(4, 0));
    try fails(error.InvalidInput, endo.apply(0, 2));
    try fails(error.InvalidArrow, problem(16, 1, 1).independent());
    try fails(error.InvalidArity, f.closure(family(15), 3, .{}));
    const huge: f.Hom = .{ .from = .{ .id = 3, .size = 255 }, .to = bits };
    try fails(error.UnsupportedHom, huge.count());
    const unit: f.Hom = .{ .from = huge.from, .to = .{ .id = 4, .size = 1 } };
    const only = try f.Family.init(unit, 1);
    try deep(only, try f.closure(only, 7, .{}));
    try equal(0, try unit.apply(0, 254));

    const idle: f.Limits = .{ .candidates = 0, .tuples = 0, .work = 0 };
    for ([_]f.Family{ only, try .init(unit, 0), try .init(none, 0) }) |source| {
        for (1..@as(usize, source.hom.from.size) + 1) |arity| {
            var projection = try f.Projection.start(source, @intCast(arity), idle);
            try deep(source, try projection.advance(idle));
            try deep(source, projection.answer);
            try equal(try source.hom.count(), projection.candidate);
            try deep(source, try projection.advance(idle));
        }
    }
}

test "K joint admission bounds supplied worlds before validation and deduplication" {
    const task = problem(2, 2, 15);
    var copies: [4]f.World = @splat(.{ .prefix = 1, .suffix = 1 });
    try fails(error.Inconclusive, task.start(&copies, .{ .tuples = 0, .work = 0 }));
    for (1..copies.len + 1) |n| {
        const worlds = copies[0..n];
        try fails(error.Inconclusive, task.start(worlds, .{ .tuples = n - 1 }));
        try fails(error.Inconclusive, task.start(worlds, .{ .work = n - 1 }));
        var cursor = try task.start(worlds, .{ .candidates = 0, .tuples = n, .work = n });
        try deep(family(15), try cursor.advance(.{ .candidates = 4, .tuples = 4, .work = 8 }));
    }
    copies[0].prefix = 0;
    try fails(error.Inconclusive, task.start(&copies, .{ .work = 1 }));
    try fails(error.UnknownWorld, task.start(&copies, .{}));
}

test "K diagonal is a joint relation and a reachable service requires coverage" {
    const diagonal = [_]f.World{
        .{ .prefix = 1, .suffix = 1 },
        .{ .prefix = 2, .suffix = 2 },
    };
    const task = problem(6, 6, 2);
    try deep(family(2), try task.joint(&diagonal));
    try deep(family(0), (try task.independent()).family);
    try fails(error.NoCoverage, task.joint(&.{}));
    try fails(error.UnknownWorld, task.joint(&.{.{ .prefix = 1, .suffix = 3 }}));
    try fails(error.UnknownWorld, task.joint(&.{.{ .prefix = 255, .suffix = 1 }}));
    try deep(family(15), (try problem(0, 0, 0).independent()).family);
}

fn image(mask: u8, inputs: u8) u8 {
    var outputs: u8 = 0;
    for (ids) |id| {
        if (mask & bit(id) != 0) outputs |= bit(oracle.compose(id, inputs));
    }
    return outputs;
}

fn relational(p: u8, q: u8, s: u8, inputs: []const u8) u8 {
    var result: u8 = 0;
    candidate: for (ids) |x| {
        for (inputs) |tuple| {
            const ps = image(p, tuple);
            const allowed = image(s, tuple);
            for (ids) |intermediate| {
                if (ps & bit(intermediate) == 0) continue;
                const output = image(q, oracle.compose(x, intermediate));
                if (output & ~allowed != 0) continue :candidate;
            }
        }
        result |= bit(x);
    }
    return result;
}

test "K graph union enlarges 1077 residuals and invents 504 solutions" {
    const erased = problem(1, 2, 6);
    try equal(0, (try erased.independent()).family.mask);
    try equal(15, relational(1, 2, 6, &.{ 0, 3 }));
    var enlarged: usize = 0;
    var false_feasible: usize = 0;
    var checked: usize = 0;
    for (1..16) |p| {
        for (1..16) |q| {
            for (1..16) |s| {
                const exact = oracle.residual(@intCast(p), @intCast(q), @intCast(s));
                const unary = relational(@intCast(p), @intCast(q), @intCast(s), &.{ 0, 3 });
                const paired = relational(@intCast(p), @intCast(q), @intCast(s), &.{1});
                try equal(exact, paired);
                try equal(exact, exact & unary);
                if (unary != exact) enlarged += 1;
                if (unary != 0 and exact == 0) false_feasible += 1;
                const task = problem(p, q, s);
                inline for (.{ 1, 2 }) |k| {
                    const projected: f.Problem = .{
                        .prefix = try f.closure(task.prefix, k, .{}),
                        .suffix = try f.closure(task.suffix, k, .{}),
                        .goal = try f.closure(task.goal, k, .{}),
                    };
                    const derived = try projected.independent();
                    try equal(if (k == 1) unary else paired, derived.family.mask);
                }
                checked += 1;
            }
        }
    }
    try equal(3375, checked);
    try equal(1077, enlarged);
    try equal(504, false_feasible);
}

test "K first exact tuple arity and joint parity across two blocks" {
    const three: f.Hom = .{ .from = .{ .id = 0, .size = 3 }, .to = bits };
    var counts = [_]usize{ 0, 0, 0 };
    for (0..256) |mask| {
        const contract = try f.Family.init(three, mask);
        var previous: u64 = 255;
        var found = false;
        for (1..4) |arity| {
            const projected = try f.closure(contract, @intCast(arity), .{});
            try expect(try contract.subset(projected));
            try equal(projected.mask, previous & projected.mask);
            try deep(projected, try f.closure(projected, @intCast(arity), .{}));
            previous = projected.mask;
            if (!found and projected.mask == mask) {
                counts[arity - 1] += 1;
                found = true;
            }
        }
        try expect(found);
    }
    try deep([3]usize{ 28, 138, 90 }, counts);

    const six: f.Hom = .{ .from = .{ .id = 2, .size = 6 }, .to = bits };
    var even: u64 = 0;
    for (0..8) |left| {
        for (0..8) |right| {
            if (@popCount(left) % 2 == @popCount(right) % 2) {
                even |= @as(u64, 1) << @intCast(8 * left + right);
            }
        }
    }
    try equal(32, @popCount(even));
    const parity = try f.Family.init(six, even);
    for (1..6) |arity| {
        const projected = try f.closure(parity, @intCast(arity), .{});
        try equal(std.math.maxInt(u64), projected.mask);
    }
    try deep(parity, try f.closure(parity, 6, .{}));
    try fails(error.Inconclusive, f.closure(parity, 5, .{ .bytes = 1 }));
    var cursor = try f.Projection.start(parity, 6, .{});
    const step: f.Limits = .{ .work = 1, .tuples = 1, .candidates = 1 };
    var steps: usize = 0;
    while (steps < 2048) : (steps += 1) {
        const answer = cursor.advance(step) catch |err| switch (err) {
            error.Inconclusive => continue,
            else => return err,
        };
        try deep(parity, answer);
        break;
    } else return error.NoProgress;
    try equal(32 * 32 + (32 * 33) / 2, steps + 1);
}

test "K interruption retains active candidate, world, input and projection witness" {
    const task = problem(15, 15, 15);
    try fails(error.Inconclusive, task.start(null, .{ .bytes = 1 }));
    var cursor = try task.start(null, .{});
    try fails(error.Inconclusive, cursor.advance(.{ .candidates = 0 }));
    try fails(error.Inconclusive, cursor.advance(.{ .tuples = 0 }));
    try fails(error.Inconclusive, cursor.advance(.{ .candidates = 0, .work = 1 }));
    const stopped = cursor;
    try fails(error.Inconclusive, cursor.advance(.{ .bytes = 1 }));
    try deep(stopped, cursor);
    try deep(family(15), try cursor.advance(.{ .candidates = 3, .tuples = 63, .work = 127 }));
    try deep(family(15), try cursor.advance(.{ .work = 0 }));
    var projection = try f.Projection.start(family(6), 1, .{});
    try fails(error.Inconclusive, projection.advance(.{ .candidates = 0 }));
    try fails(error.Inconclusive, projection.advance(.{ .tuples = 0 }));
    try fails(error.Inconclusive, projection.advance(.{ .work = 0 }));
    try deep(family(15), try projection.advance(.{ .candidates = 3, .tuples = 7, .work = 12 }));
}

fn use(candidate: u32, id: u32) e.Use {
    return .{ .candidate = candidate, .occurrence = id, .world = id, .composite = 4, .support = 9 };
}

fn labels(comptime count: usize, mask: usize) [count]u1 {
    var result: [count]u1 = undefined;
    for (&result, 0..) |*out, i| out.* = @truncate(mask >> @intCast(i));
    return result;
}

fn checkTransports(
    comptime n: usize,
    comptime middle: usize,
    uses: [n]e.Use,
    expected: usize,
) !void {
    const T = e.Transport(n, middle);
    var permutation = uses;
    std.mem.reverse(e.Use, &permutation);
    const substitution = [_]e.Substitution{.{ .target = 7, .source = 0 }};
    var renamed = permutation;
    for (&renamed) |*entry| entry.candidate = 7;
    var count: usize = 0;
    while (count < 1 << (n * middle)) : (count += 1) {
        const original = labels(n * middle, count);
        const local = try T.abstract(uses, original);
        try deep(original, try local.evaluate(uses));
        for (local.rows, uses, 0..) |row, actual, i| {
            try deep(actual, row.use);
            for (row.outputs, 0..) |label, j| try equal(original[j * n + i], label);
        }
        var reversed: T.Whole = undefined;
        for (0..middle) |j| {
            for (0..n) |i| reversed[j * n + i] = original[j * n + n - 1 - i];
        }
        try deep(reversed, try local.evaluate(permutation));
        try deep(local, try T.abstract(permutation, reversed));
        const pulled = try local.pullback(n, &substitution);
        try deep(try T.abstract(renamed, reversed), pulled);
        const restored = try T.restore(renamed, try pulled.freeze());
        try deep(reversed, try restored.evaluate(renamed));
        try deep(pulled, try T.abstract(renamed, try restored.evaluate(renamed)));
    }
    try equal(expected, count);
}

test "K diagonal triangle full product witnesses, all middle labels and world permutations" {
    const diagonal = [_]e.Use{ use(0, 0), use(0, 3) };
    const triangle = [_]e.Use{ use(0, 0), use(0, 1), use(0, 3) };
    const full = [_]e.Use{ use(0, 0), use(0, 1), use(0, 2), use(0, 3) };
    try checkTransports(2, 1, diagonal, 4);
    try checkTransports(3, 1, triangle, 8);
    try checkTransports(4, 1, full, 16);
    try checkTransports(2, 2, diagonal, 16);
    try checkTransports(3, 2, triangle, 64);
    try checkTransports(4, 2, full, 256);
}

test "K reindexing selects complete fibers and respects identity and composition" {
    const uses = [_]e.Use{ use(1, 3), use(2, 3), use(1, 4) };
    const base = try e.Transport(3, 1).abstract(uses, .{ 1, 0, 0 });
    try deep(base, try base.pullback(3, &.{
        .{ .target = 1, .source = 1 }, .{ .target = 2, .source = 2 },
    }));
    const selected = try base.pullback(4, &.{
        .{ .target = 3, .source = 1 }, .{ .target = 4, .source = 1 },
    });
    const first = try selected.pullback(2, &.{.{ .target = 5, .source = 4 }});
    const direct = try base.pullback(2, &.{.{ .target = 5, .source = 1 }});
    try deep(first, direct);
    const restricted = try base.restrict(2, .{ use(1, 3), use(1, 4) });
    try deep(first, try restricted.pullback(2, &.{.{ .target = 5, .source = 1 }}));
    try deep([2]u1{ 1, 0 }, try first.evaluate(.{ use(5, 3), use(5, 4) }));
    const empty = try base.pullback(0, &.{.{ .target = 9, .source = 0 }});
    try deep([0]u1{}, try empty.evaluate(.{}));
    try fails(error.InvalidFiberSize, base.pullback(1, &.{.{ .target = 9, .source = 1 }}));
    try fails(error.AmbiguousSubstitution, base.pullback(3, &.{
        .{ .target = 9, .source = 1 }, .{ .target = 9, .source = 2 },
    }));
}

test "K overlap glues eight of sixteen local pairs, also after substitution and restoration" {
    const Pair = e.Transport(2, 1);
    const a = use(1, 0);
    const b = use(1, 1);
    const c = use(1, 2);
    const map = [_]e.Substitution{.{ .target = 2, .source = 1 }};
    const ab = [_]e.Use{ use(2, 0), use(2, 1) };
    const bc = [_]e.Use{ use(2, 1), use(2, 2) };
    var other = b;
    other.occurrence = 99;
    var compatible: usize = 0;
    var rejected: usize = 0;
    for (0..4) |l| {
        for (0..4) |r| {
            const lp = labels(2, l);
            const rp = labels(2, r);
            const left = try Pair.abstract(.{ a, b }, lp);
            const right = try Pair.abstract(.{ b, c }, rp);
            const independent = try Pair.abstract(.{ other, c }, rp);
            const four = try left.glue(2, independent, 4);
            try deep([4]u1{ lp[0], lp[1], rp[0], rp[1] }, try four.evaluate(.{ a, b, other, c }));
            const l2 = try Pair.restore(ab, try (try left.pullback(2, &map)).freeze());
            const r2 = try Pair.restore(bc, try (try right.pullback(2, &map)).freeze());
            if (lp[1] != rp[0]) {
                try fails(error.Disagreement, left.glue(2, right, 3));
                try fails(error.Disagreement, l2.glue(2, r2, 3));
                rejected += 1;
                continue;
            }
            const glued = try left.glue(2, right, 3);
            try deep(left, try glued.restrict(2, .{ a, b }));
            try deep(right, try glued.restrict(2, .{ b, c }));
            try deep(try glued.pullback(3, &map), try l2.glue(2, r2, 3));
            try deep([3]u1{ lp[0], lp[1], rp[1] }, try glued.evaluate(.{ a, b, c }));
            compatible += 1;
        }
    }
    try equal(8, compatible);
    try equal(8, rejected);
}

test "K evidence identity, associative gluing, empty assignments and repeated worlds" {
    const a = use(1, 0);
    const b = use(1, 1);
    var c = b;
    c.occurrence = 2;
    const One = e.Transport(1, 1);
    const x = try One.abstract(.{a}, .{1});
    const y = try One.abstract(.{b}, .{0});
    const z = try One.abstract(.{c}, .{1});
    const first = try (try x.glue(1, y, 2)).glue(1, z, 3);
    const second = try x.glue(2, try y.glue(1, z, 2), 3);
    try deep(first, second);
    try deep([3]u1{ 1, 0, 1 }, try first.evaluate(.{ a, b, c }));
    const empty = try e.Transport(0, 1).abstract(.{}, .{});
    try deep(first, try first.glue(0, empty, 3));
    try deep(empty, try empty.glue(0, empty, 0));
    const unit = try e.Transport(2, 0).abstract(.{ a, b }, .{});
    try deep([0]u1{}, try unit.evaluate(.{ b, a }));
    try fails(error.DuplicateUse, e.Transport(2, 1).abstract(.{ a, a }, .{ 0, 0 }));
    try fails(error.DuplicateUse, first.evaluate(.{ a, b, b }));
}

test "K equal witness counts cannot justify a different assignment or stale support" {
    const Pair = e.Transport(2, 1);
    const uses = [_]e.Use{ use(0, 1), use(0, 2) };
    const fit = try Pair.abstract(uses, .{ 0, 1 });
    const original = try fit.freeze();
    var mutant = original;
    std.mem.swap([1]u8, &mutant[0].outputs, &mutant[1].outputs);
    const reassigned = try Pair.restore(uses, mutant);
    try deep([2]u1{ 1, 0 }, try reassigned.evaluate(uses));
    try expect(!std.meta.eql(try fit.evaluate(uses), try reassigned.evaluate(uses)));
    mutant = original;
    mutant[0].use.support += 1;
    try fails(error.IncompatibleUse, Pair.restore(uses, mutant));
    const stale = try Pair.abstract(.{ mutant[0].use, uses[1] }, .{ 0, 1 });
    try fails(error.IncompatibleUse, fit.glue(2, stale, 2));
    mutant = original;
    mutant[0].use.world = mutant[1].use.world;
    try fails(error.IncompatibleUse, Pair.restore(uses, mutant));
    mutant = original;
    mutant[1].use.occurrence += 1;
    try fails(error.MissingUse, Pair.restore(uses, mutant));
    mutant = original;
    mutant[0].outputs[0] = 2;
    try fails(error.InvalidLabel, Pair.restore(uses, mutant));
    mutant = original;
    mutant[1] = mutant[0];
    try fails(error.DuplicateUse, Pair.restore(uses, mutant));
    mutant = original;
    std.mem.reverse(@TypeOf(mutant[0]), &mutant);
    try fails(error.NoncanonicalOrder, Pair.restore(uses, mutant));
}

test "two wide evidence rows keep each label attached to its use" {
    const width = 65536;
    const T = e.Transport(2, width);
    const uses = [2]e.Use{ use(7, 9), use(7, 2) };
    var whole: T.Whole = undefined;
    for (0..width) |i| {
        whole[2 * i] = @truncate(i);
        whole[2 * i + 1] = @truncate(i >> 3);
    }
    const local = try T.abstract(uses, whole);
    try deep(uses[1], local.rows[0].use);
    try deep(uses[0], local.rows[1].use);
    const restored = try T.restore(uses, try local.freeze());
    const reversed = try restored.evaluate(.{ uses[1], uses[0] });
    for (0..width) |i| {
        try equal(whole[2 * i + 1], reversed[2 * i]);
        try equal(whole[2 * i], reversed[2 * i + 1]);
    }
    try fails(error.DuplicateUse, T.abstract(.{ uses[0], uses[0] }, whole));
}

test "restoring wide evidence checks the bijection without expanding the assignment" {
    const T = e.Transport(16, 65536);
    const Storage = struct {
        var snapshot: T.Snapshot = undefined;
        var restored: T = undefined;
    };
    var uses: [16]e.Use = undefined;
    for (&Storage.snapshot, 0..) |*entry, i| {
        entry.use = use(0, @intCast(i));
        @memset(&entry.outputs, @intCast(i % 2));
        uses[15 - i] = entry.use;
    }
    Storage.restored = try T.restore(uses, Storage.snapshot);
    for (&Storage.restored.rows, 0..) |*row, i| {
        try deep(uses[15 - i], row.use);
        try equal(i % 2, row.outputs[65535]);
    }
}

test "restore and evaluation check duplicate keys before changed support on a repeated use" {
    const T = e.Transport(2, 0);
    const a = use(0, 5);
    const b = use(0, 9);
    const local = try T.abstract(.{ a, b }, .{});
    var stale = a;
    stale.support += 1;
    const saved = try local.freeze();
    try fails(error.DuplicateUse, T.restore(.{ a, stale }, saved));
    try fails(error.DuplicateUse, local.evaluate(.{ a, stale }));
    try fails(error.IncompatibleUse, T.restore(.{ stale, a }, saved));
    try fails(error.IncompatibleUse, local.evaluate(.{ stale, a }));
}

test "substitutions preserve noncontiguous targets, empty fibers and duplicate detection" {
    const low = use(0, 0);
    const high = use(std.math.maxInt(u32), 7);
    const original = try e.Transport(2, 1).abstract(.{ high, low }, .{ 1, 0 });
    const map = [_]e.Substitution{
        .{ .target = 10, .source = high.candidate },
        .{ .target = 1, .source = 3 },
        .{ .target = 4, .source = low.candidate },
        .{ .target = 1, .source = 6 },
    };
    const pulled = try original.pullback(2, map[0..3]);
    try deep([2]u1{ 0, 1 }, try pulled.evaluate(.{ use(4, 0), use(10, 7) }));
    try fails(error.AmbiguousSubstitution, original.pullback(2, &map));
    const empty = try original.restrict(0, .{});
    try fails(error.AmbiguousSubstitution, empty.pullback(0, &map));
    try fails(error.MissingUse, empty.restrict(1, .{low}));
}
