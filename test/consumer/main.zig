const p = @import("praxis");
const d = @import("praxis_data");

test "portable modules share one data vocabulary" {
    const m = p.data.Machine{
        .states = &.{.{ .sort = 0, .view = 17 }},
        .action_count = 1,
        .edges = &.{.{ .target = 0, .output = 2 }},
    };
    const e: d.Edge = try m.transition(0, 0);
    if (e.target != 0 or e.output != 2) return error.UnexpectedEdge;
}

const std = @import("std");
const l = p.language;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;
const identity = l.Converter{ .values = .{ 0, 1 } };
const complement = l.Converter{ .values = .{ 1, 0 } };

test "an independent author fills either slot across a checkpoint" {
    const open = try l.Residual.enter(l.Term.xor(), 10);
    try equal(l.Status.missing_both, try open.status());
    const partial = try open.bind(.first, identity);
    try equal(4, (try partial.status()).missing_second);
    try fails(error.Incomplete, partial.respond(0));
    try fails(error.Blocked, partial.bind(.second, identity));
    var buf: [l.record_size]u8 = undefined;
    const saved = try partial.freeze(&buf);
    try std.testing.expectEqualSlices(u8, "PXB1\x0a\x01\x04\x02\x05\x01\x04\x01\x05\x07", saved);
    const restored = try l.Residual.restore(saved);
    const armed = try restored.bind(.second, complement);
    try equal(l.Status.waiting, try armed.status());
    const reverse = try open.bind(.second, complement);
    try equal(2, (try reverse.status()).missing_first);
    try equal(armed, try reverse.bind(.first, identity));
    const done = try armed.respond(1);
    try equal(1, (try done.status()).returned);
    try equal(done, try done.respond(1));
    try fails(error.Conflict, done.respond(0));
    for (0..saved.len) |n| try fails(error.InvalidRecord, l.Residual.restore(saved[0..n]));
    buf[7] = 1;
    try fails(error.Incomplete, l.Residual.restore(saved));
    buf[8] = 255;
    try fails(error.InvalidRecord, l.Residual.restore(saved));
}

test "sharing a converter cannot recover an erased input unless the observer restores it" {
    const erased = try l.Term.init(&.{ .zero, .first });
    const restored = try l.Term.init(&.{ .zero, .first, .reply, .xor_bits });
    try equal(0, (try p.law.derive(erased)).bindSecond(0, 9));
    try equal(3, (try p.law.derive(restored)).bindSecond(0, 9));
    const diagonal = try l.Term.init(&.{ .reply, .first, .reply, .first, .xor_bits });
    try equal(0, (try p.law.derive(diagonal)).bindSecond(0, 9));
    try fails(error.InvalidTerm, l.Term.init(&.{.first}));
    try fails(error.InvalidTerm, l.Term.init(&.{ .zero, .one }));
}

test "§9.7 keeping both alternatives loses a later nested observation" {
    const Domain = p.factor.Restricted(2);
    var rows: [2]u64 = undefined;
    const first: u64 = 1;
    for ([_]u64{ 1, 3 }, &rows) |second, *row| {
        const total = first + second;
        const first_callback = first - 1;
        const last = first_callback + second;
        const old = first | ((total % 2) << 1) | ((total % 2) << 2) | (first_callback << 3) |
            (((total -| 1) % 2) << 4) | (((total -| 2) % 2) << 5);
        const retained: u64 = @intFromBool(second == 1);
        row.* = old | (((last -| 2) % 2) << 6) | (retained << 7);
    }
    const pair = [_]u64{ 1, 2, 4, 8, 16, 32 };
    const result = try Domain.derive(&pair, &.{64}, .{ .complete = &rows });
    try equal(.impossible, std.meta.activeTag(result));
    try equal(0, result.impossible.question);
    try equal(64, (result.impossible.left ^ result.impossible.right) & 127);
    const refined = pair ++ [_]u64{128};
    const repair = try Domain.derive(&refined, &.{64}, .{ .complete = &rows });
    try equal(.exact, std.meta.activeTag(repair));
    for (rows, 0..) |row, expected| {
        const saved = try p.factor.answers(row, &refined);
        try equal(expected, try repair.exact.decode(saved));
    }
}

test "§7.1 a saved prefix supports either late selector in the declared order" {
    const alloc = std.testing.allocator;
    const context = p.run.context;
    var budget = d.DerivationLimits{};
    var image = try p.compiler.context.compileLate(alloc, .{ .tables = &.{ 193, 59 } }, &budget);
    defer image.deinit();
    var wrong = image.expected;
    wrong.binding[0] ^= 1;
    try fails(error.WrongPlan, context.admitLate(alloc, image.bytes, wrong, .{}));
    const plan = try context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    var stream = context.Late.initial(plan);
    try stream.push(.b);
    try stream.push(.a);
    try stream.push(.b);
    var buf: [p.run.cut_size]u8 = undefined;
    const saved = try stream.freeze(&buf);
    for ([_]bool{ false, true }, 0..) |answer, ordinal| {
        var trial = try context.Late.restore(plan, saved);
        try fails(error.InvalidSelector, trial.finish(2));
        try equal(answer, try trial.finish(@intCast(ordinal)));
        try fails(error.Finished, trial.push(.a));
        try fails(error.Finished, trial.push(.b));
        try fails(error.Finished, trial.finish(0));
        try fails(error.Finished, trial.finish(1));
    }
    var reversed = try p.compiler.context.compileLate(alloc, .{ .tables = &.{ 59, 193 } }, &budget);
    defer reversed.deinit();
    const other = try context.admitLate(alloc, reversed.bytes, reversed.expected, .{});
    defer other.deinit();
    try fails(error.WrongPlan, context.Late.restore(other, saved));
    buf[buf.len - 1] ^= 1;
    try fails(error.BadDigest, context.Late.restore(plan, saved));
}

test {
    _ = @import("boolean_link.zig");
}
