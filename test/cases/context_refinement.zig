const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle").pending;
const Pair = p.data.context.Pair;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const reject = std.testing.expectError;

fn observations(i: usize) Pair {
    const target: u7 = @bitCast(oracle.observe(@intCast(i)));
    return .{ .old = target & 63, .target = target };
}

test "§9.7 the exact supplement for 4096 histories survives erasure and withdrawal at save" {
    var limits = p.data.DerivationLimits{};
    var solution = blk: {
        const pairs = try alloc.alloc(Pair, 4096);
        defer alloc.free(pairs);
        for (pairs, 0..) |*pair, i| pair.* = observations(i);
        break :blk try p.compiler.context.compileRefinement(alloc, pairs, &limits);
    };
    defer solution.deinit();
    const t = solution.table;
    try equal(16, t.old_count);
    try equal(19, t.joint_count);
    try equal(2, t.alphabet);

    var images: [64][2]?u64 = @splat(.{ null, null });
    for (0..4096) |i| {
        errdefer std.debug.print("flags 0x{x}\n", .{i});
        const pair = observations(i);
        const x = @popCount(i & 15);
        const z = @popCount(i);
        const y = @popCount(i & 255);
        // Check the entire observation against cumulative sums, including
        // skipping the first intervention and compensation at zero.
        const after = if (x == 0) z + 1 else z - 1;
        const expected = oracle.Observations{
            .after_first = @truncate(x),
            .after_second = @truncate(y),
            .after_third = @truncate(z),
            .first_down = @truncate(x -| 1),
            .final_down = @truncate(z -| 1),
            .final_nested = @truncate(z -| 2),
            .sequential_nested = @truncate(after -| 2),
        };
        try equal(@as(u7, @bitCast(expected)), pair.target);
        const cell = &images[@intCast(pair.old)][@intFromBool(x > 0 and z == 2)];
        if (cell.*) |prior| try equal(prior, pair.target);
        cell.* = pair.target;
        const label = try t.save(pair.old, pair.target);
        try equal(pair.target, try t.resolve(pair.old, label));
    }

    var singletons: usize = 0;
    var splits: usize = 0;
    for (images, 0..) |fiber, old| {
        const first = fiber[0] orelse fiber[1] orelse continue;
        if (fiber[0] != null and fiber[1] != null) {
            splits += 1;
            const second = fiber[1].?;
            try expect(first != second);
            try equal(2, try t.width(old));
            try reject(error.MissingSupport, t.save(old, null));
            try reject(error.MissingSupport, t.resolve(old, null));
            for ([_]u64{ @min(first, second), @max(first, second) }, 0..) |target, label| {
                try equal(label, (try t.save(old, target)).?);
                try equal(target, try t.resolve(old, @intCast(label)));
            }
            try reject(error.InvalidLabel, t.resolve(old, 2));
        } else {
            singletons += 1;
            try equal(1, try t.width(old));
            try equal(null, try t.save(old, null));
            try equal(null, try t.save(old, first));
            try equal(first, try t.resolve(old, null));
            try reject(error.UnreachableInput, t.save(old, first ^ 64));
        }
    }
    try equal(13, singletons);
    try equal(3, splits);
}

test "§9.7 each split retains the nested read that distinguishes its two histories" {
    const cases = [_]u12{ 0x011, 0x101, 0x003 };
    var pairs: [6]Pair = undefined;
    for (cases, 0..) |flags, i| {
        pairs[2 * i] = observations(flags);
        pairs[2 * i + 1] = observations(flags | 0x600);
    }
    var limits = p.data.DerivationLimits{};
    var solution = try p.compiler.context.compileRefinement(alloc, &pairs, &limits);
    defer solution.deinit();
    const t = solution.table;
    try equal(3, t.old_count);
    try equal(6, t.joint_count);
    for (0..cases.len) |i| {
        const left = pairs[2 * i];
        const right = pairs[2 * i + 1];
        try equal(left.old, right.old);
        try equal(64, left.target ^ right.target);
        const label = (try t.save(left.old, left.target)).?;
        try reject(error.MissingSupport, t.save(left.old, null));
        try equal(left.target, try t.resolve(left.old, label));
        try equal(right.target, try t.resolve(left.old, label ^ 1));
    }
}

test "§9.7 labels rank the distinct supported targets separately within each old class" {
    const high = std.math.maxInt(u64);
    const pairs = [_]Pair{
        .{ .old = 41, .target = high },
        .{ .old = high, .target = 9 },
        .{ .old = 41, .target = 9 },
        .{ .old = high, .target = 12 },
        .{ .old = 41, .target = 0 },
        .{ .old = 41, .target = 9 },
    };
    var limits = p.data.DerivationLimits{};
    var solution = try p.compiler.context.compileRefinement(alloc, &pairs, &limits);
    defer solution.deinit();
    const t = solution.table;
    try equal(2, t.old_count);
    try equal(5, t.joint_count);
    try equal(3, t.alphabet);
    try equal(3, try t.width(41));
    try equal(2, try t.width(high));
    for (pairs, [_]u32{ 2, 0, 1, 1, 0, 1 }) |pair, expected| {
        try equal(expected, (try t.save(pair.old, pair.target)).?);
        try equal(pair.target, try t.resolve(pair.old, expected));
    }
    try reject(error.UnreachableInput, t.save(41, 12));
    try reject(error.UnreachableInput, t.save(0, 0));
    try reject(error.UnreachableInput, t.resolve(0, 0));
    try reject(error.InvalidLabel, t.resolve(high, 2));
    try reject(error.InvalidLabel, t.resolve(41, 3));
}

const small = [_]Pair{
    .{ .old = 9, .target = 2 },
    .{ .old = 0, .target = 8 },
    .{ .old = 9, .target = 1 },
    .{ .old = 0, .target = 8 },
};
const compile = p.compiler.context.compileRefinement;

fn load(a: std.mem.Allocator) !void {
    var limits = p.data.DerivationLimits{};
    var result = try compile(a, &small, &limits);
    defer result.deinit();
    try equal(3, result.table.image.len);
    // The fixed allocator retains the same checked image through both views.
    if (result.storage) |bytes| {
        try expect(@TypeOf(bytes) == []const u8);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(result.table.image), bytes);
    }
    try reject(error.InvalidLabel, result.table.resolve(0, 0));
}

test "§9.7 reject missing, extra and repeated targets and false widths" {
    const verify = p.compiler.context.verifyRefinement;
    var limits = p.data.DerivationLimits{};
    var result = try compile(alloc, &small, &limits);
    defer result.deinit();
    const t = result.table;
    var table = t;
    table.alphabet = 1;
    try reject(error.InvalidCertificate, verify(alloc, &small, table, &limits));
    table = t;
    table.old_count += 1;
    try reject(error.InvalidCertificate, verify(alloc, &small, table, &limits));
    table = t;
    table.image = t.image[1..];
    table.joint_count -= 1;
    table.old_count -= 1;
    try reject(error.InvalidCertificate, verify(alloc, &small, table, &limits));
    var image = [_]Pair{ small[1], small[2], small[0], small[0] };
    table = t;
    table.image = &image;
    table.joint_count = 4;
    table.alphabet = 3;
    try reject(error.InvalidCertificate, verify(alloc, &small, table, &limits));
    image[3].target = 3;
    try reject(error.InvalidCertificate, verify(alloc, &small, table, &limits));
}

test "§9.7 a failed compilation releases scratch and preserves prior labels" {
    try std.testing.checkAllAllocationFailures(alloc, load, .{});
    var memory: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(memory[1..]);
    try load(fixed.allocator());
    try equal(0, fixed.end_index);
    var limits = p.data.DerivationLimits{};
    try reject(error.EmptySupport, compile(alloc, &.{}, &limits));
    const before = limits.max_work;
    var result = try compile(alloc, &small, &limits);
    defer result.deinit();
    const label = try result.table.save(9, 2);
    var exact = p.data.DerivationLimits{
        .max_work = before - limits.max_work,
        .max_edges = 4,
        .max_states = 3,
        .max_frontier_bytes = @sizeOf(Pair) * 4,
    };
    inline for (.{ "max_work", "max_states", "max_edges", "max_frontier_bytes" }) |field| {
        var short = exact;
        @field(short, field) -= 1;
        try reject(error.Exhausted, compile(fixed.allocator(), &small, &short));
        try equal(0, fixed.end_index);
    }
    var expired = std.atomic.Value(bool).init(true);
    limits.expired = &expired;
    try reject(error.Exhausted, compile(alloc, &small, &limits));
    var final = try compile(alloc, &small, &exact);
    defer final.deinit();
    try equal(0, exact.max_work);
    try equal(2, try result.table.resolve(9, label));
}

test "§10.3 independent refinement verification observes expiration on scratch release" {
    const verify = p.compiler.context.verifyRefinement;
    var pairs: [4097]Pair = undefined;
    for ([_]usize{ 1, 255, 256, 257, 4097 }) |n| {
        const source = pairs[0..n];
        for (source, 0..) |*pair, i| pair.* = .{ .old = 0, .target = n - i };
        var budget = p.data.DerivationLimits{};
        var result = try compile(alloc, source, &budget);
        defer result.deinit();
        var timer = @import("oracle").ExpireOnFree{};
        var limits = p.data.DerivationLimits{ .expired = &timer.signal };
        try reject(error.Exhausted, verify(timer.allocator(), source, result.table, &limits));
        try expect(timer.signal.load(.monotonic));
        try verify(alloc, source, result.table, &budget);
        for (source, 0..) |pair, i| try equal(n - i, pair.target);
    }
}

test "§10.3 fund the scan, retained image and independent replay before allocating" {
    for ([_]u64{ 48, 50, 95, 60, 95 }, [_]usize{ 0, 1, 2, 0, 1 }) |work, index| {
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        var limits = p.data.DerivationLimits{ .max_work = work };
        try reject(error.Exhausted, compile(fail.allocator(), &small, &limits));
        try expect(!fail.has_induced_failure);
    }
    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var empty = p.data.DerivationLimits{ .max_states = 0 };
    try reject(error.Exhausted, compile(fail.allocator(), &small, &empty));
    try expect(!fail.has_induced_failure);
}

test "§10.3 duplicate sources pay only for the midpoint probes they need" {
    const verify = p.compiler.context.verifyRefinement;
    var pairs = small;
    for ([_]Pair{ small[2], small[1] }, [_]u64{ 45, 46 }) |duplicate, checks| {
        pairs[3] = duplicate;
        var budget = p.data.DerivationLimits{ .max_work = 51 + checks };
        var result = try compile(alloc, &pairs, &budget);
        defer result.deinit();
        try equal(0, budget.max_work);

        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        budget = .{ .max_work = 44 };
        try reject(error.Exhausted, verify(fail.allocator(), &pairs, result.table, &budget));
        try expect(!fail.has_induced_failure);
        budget = .{ .max_work = checks - 1 };
        try reject(error.Exhausted, verify(fail.allocator(), &pairs, result.table, &budget));
        try expect(!fail.has_induced_failure);
        for ([_]usize{ 1, 2 }) |index| {
            fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
            budget = .{ .max_work = 51 + checks - 1 };
            try reject(error.Exhausted, compile(fail.allocator(), &pairs, &budget));
            try expect(!fail.has_induced_failure);
        }
        budget = .{ .max_work = checks };
        try verify(alloc, &pairs, result.table, &budget);
        try equal(0, budget.max_work);

        // At 45 the checker must count six probes before allocating.
        // At 46 it can afford every depth without searching first.
        const probes: u64 = if (checks == 45) 6 else 0;
        fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        budget = .{ .max_work = checks };
        try reject(error.OutOfMemory, verify(fail.allocator(), &pairs, result.table, &budget));
        try equal(checks - probes - 3, budget.max_work);
        try reject(error.Exhausted, verify(alloc, &pairs, result.table, &budget));
        for ([_]usize{ 1, 2 }) |index| {
            fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
            budget = .{ .max_work = 51 + checks };
            try reject(error.OutOfMemory, compile(fail.allocator(), &pairs, &budget));
            const init: u64 = if (index == 2) 3 else 0;
            try equal(checks - probes - init, budget.max_work);
        }

        // A missing pair may take more probes than a valid duplicate.
        // Its rejection does not need the remaining rank replays.
        var missing = pairs;
        missing[3] = .{ .old = 0, .target = 0 };
        budget = .{ .max_work = checks };
        try reject(error.InvalidCertificate, verify(alloc, &missing, result.table, &budget));
    }
}
