const std = @import("std");
const factor = @import("praxis").factor;
const oracle = @import("oracle").pending;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Domain = factor.Restricted(19);
const a = [_]u64{ 1, 2, 4, 8 };
const b = [_]u64{ 1, 2, 4, 16, 32 };
const either = [_]u64{ 1, 2, 4, 8, 16, 32 };
const extended = either ++ [_]u64{64};
const saved = either ++ [_]u64{128};

const Fiber = struct {
    cells: [2]?u7 = .{ null, null },

    fn record(self: *Fiber, target: u7) !u1 {
        for (&self.cells, 0..) |*cell, i| {
            if (cell.* == null) cell.* = target;
            if (cell.* == target) return @intCast(i);
        }
        return error.ThirdTarget;
    }

    fn resolve(self: Fiber, supplement: ?u1) ?u7 {
        if (self.cells[1] == null) return self.cells[0];
        return self.cells[supplement orelse return null];
    }
};

fn signature(flags: u12) u7 {
    return @bitCast(oracle.observe(flags));
}

test "§9.7 every callback reads the correct cumulative prefix before compensation" {
    for (0..4096) |i| {
        const x = @popCount(i & 0x00f);
        const y = @popCount(i & 0x0ff);
        const z = @popCount(i);
        const after_a = if (x == 0) z + 1 else z - 1;
        const observed = oracle.observe(@intCast(i));
        try equal(x % 2, observed.after_first);
        try equal(y % 2, observed.after_second);
        try equal(z % 2, observed.after_third);
        try equal((x -| 1) % 2, observed.first_down);
        try equal((z -| 1) % 2, observed.final_down);
        try equal((z -| 2) % 2, observed.final_nested);
        try equal((after_a -| 2) % 2, observed.sequential_nested);
    }
}

fn checkImage(rows: []const u64, questions: []const u64, expected: u32) !void {
    const image = try Domain.derive(questions, questions, .{ .complete = rows });
    try equal(.exact, std.meta.activeTag(image));
    try equal(expected, image.exact.count);
}

test "§9.7 the choice of A or B cannot answer A followed by B" {
    var rows: [4096]u64 = undefined;
    var fibers: [64]Fiber = @splat(.{});
    for (&rows, 0..) |*row, i| {
        const target = signature(@intCast(i));
        const old: u6 = @truncate(target);
        const label = try fibers[old].record(target);
        row.* = (@as(u64, i) << 8) | (@as(u64, label) << 7) | target;
    }
    try checkImage(&rows, &a, 12);
    try checkImage(&rows, &b, 12);
    try checkImage(&rows, &either, 16);
    try checkImage(&rows, &extended, 19);

    const after_a_only = a ++ [_]u64{64};
    const skip_a = try Domain.derive(
        &after_a_only,
        &extended,
        .{ .complete = &.{ rows[0x100], rows[0x700] } },
    );
    try equal(.impossible, std.meta.activeTag(skip_a));
    try equal(5, skip_a.impossible.question);

    const inventory = factor.Inventory{ .complete = &rows };
    const lost = try Domain.derive(&either, &extended, inventory);
    try equal(.impossible, std.meta.activeTag(lost));
    const witness = lost.impossible;
    try equal(6, witness.question);
    for ([_]u64{ witness.left, witness.right }) |row| {
        try expect(row >> 8 < rows.len);
        const flags: u12 = @intCast(row >> 8);
        try equal(row, rows[flags]);
        try equal(row & 127, signature(flags));
    }
    try equal(64, (witness.left ^ witness.right) & 127);

    const repaired = try Domain.derive(&saved, &extended, inventory);
    try equal(.exact, std.meta.activeTag(repaired));
    try equal(19, repaired.exact.count);
    const forget = try Domain.derive(&extended, &either, inventory);
    try equal(.exact, std.meta.activeTag(forget));
    var split: usize = 0;
    var single: usize = 0;
    for (fibers) |fiber| {
        if (fiber.cells[0] == null) continue;
        if (fiber.resolve(null) == null) split += 1 else single += 1;
    }
    try equal(13, single);
    try equal(3, split);
    for (rows) |row| {
        const old: u6 = @truncate(row);
        const target: u7 = @truncate(row);
        const label: u1 = @truncate(row >> 7);
        const fiber = fibers[old];
        try equal(old, try forget.exact.decode(target));
        try equal(target, try repaired.exact.decode(try factor.answers(row, &saved)));
        try equal(target, fiber.resolve(label).?);
        if (fiber.resolve(null)) |known| {
            try equal(target, known);
        } else {
            try expect(fiber.resolve(label ^ 1).? != target);
        }
    }
}

test "§9.7 losing the source before save blocks C in each split class" {
    for ([_]u12{ 0x011, 0x101, 0x003 }) |flags| {
        const left = signature(flags);
        const right = signature(flags | 0x600);
        try equal(64, left ^ right);
        var fiber = Fiber{};
        const retained = try fiber.record(left);
        _ = try fiber.record(right);
        try equal(null, fiber.resolve(null));
        try equal(left, fiber.resolve(retained).?);
        const unsupported = try Domain.derive(
            &either,
            &extended,
            .{ .complete = &.{ left, right } },
        );
        try equal(.impossible, std.meta.activeTag(unsupported));
    }
}
