const std = @import("std");
const praxis = @import("praxis");
const q = praxis.quotient;
const amendments = praxis.amendments;
const d = praxis.data;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

fn bit(i: usize) usize {
    return @as(usize, 1) << @intCast(i);
}

fn policies(n: usize, mask: usize) u32 {
    var menu: u32 = 1;
    for (0..n) |r| {
        var extended: u32 = 0;
        for (0..bit(r)) |prefix| {
            if ((menu >> @intCast(prefix)) & 1 == 0) continue;
            const choices: u32 = @intCast((mask >> @intCast(2 * r)) & 3);
            extended |= choices << @intCast(2 * prefix);
        }
        menu = extended;
    }
    return menu;
}

fn graph(n: usize, policy: usize) usize {
    var demand: usize = 0;
    for (0..n) |i| demand |= bit(2 * (n - 1 - i) + @intFromBool(policy & bit(i) != 0));
    return demand;
}

fn leastAdditions(n: usize, left: usize, right: usize) usize {
    var best = bit(2 * n) - 1;
    for (0..bit(n)) |f| {
        const demand = graph(n, f);
        const x = demand & ~left;
        const y = demand & ~right;
        if (x == y) continue;
        for ([_]usize{ x, y }) |candidate| {
            if (candidate == best) continue;
            const first = bit(@ctz(best ^ candidate));
            if (@popCount(candidate) < @popCount(best) or
                (@popCount(candidate) == @popCount(best) and candidate & first != 0))
            {
                best = candidate;
            }
        }
    }
    return best;
}

fn checkRows(n: usize, result: q.Result, actions: usize) !void {
    const table = result.machine;
    try equal(actions, table.action_count);
    try equal(bit(2 * n), result.classes.len);
    try equal(table.states.len * actions, table.edges.len);
    for (result.classes, 0..) |class, mask| {
        const state = table.states[class];
        try equal(0, state.sort);
        try equal(policies(n, mask), state.view);
        for (0..actions) |a| {
            const edge = try table.transition(class, @intCast(a));
            const atom = bit(a % (2 * n));
            const after = if (a < 2 * n) mask & ~atom else mask | atom;
            try equal(0, edge.output);
            try equal(result.classes[after], edge.target);
            try equal(policies(n, after), table.states[edge.target].view);
        }
        try expectError(error.InvalidAction, table.transition(class, @intCast(actions)));
    }
}

test "all permission tables, idempotent edits, row labels and refinements" {
    const counts = [_][]const u32{ &.{4}, &.{ 10, 16 }, &.{ 28, 55, 64 }, &.{ 82, 190, 244, 256 } };
    for (counts, 1..) |expected, n| {
        for (
            [_]amendments.Mode{ .inspect, .remove, .edit },
            [_]usize{ 0, 2 * n, 4 * n },
        ) |mode, actions| {
            var result = try amendments.compile(alloc, @intCast(n), mode, .{});
            defer result.deinit();
            const rounds = if (mode == .edit) expected else expected[0..1];
            try equal(rounds.len, result.rounds.len);
            for (rounds, result.rounds) |count, round| {
                try equal(count, round.count);
                try equal(bit(2 * n), round.classes.len);
            }
            try equal(rounds[rounds.len - 1], result.machine.states.len);
            try checkRows(n, result, actions);
        }
    }
}

test "each strict refinement first separates exactly the pairs at that distance" {
    var buffer: [64 * 1024]u8 = undefined;
    for (1..5) |n| {
        var result = try amendments.compile(alloc, @intCast(n), .edit, .{});
        defer result.deinit();
        for (result.classes, 0..) |right, y| {
            try equal(y, right);
            for (result.classes[0..y], 0..) |left, x| {
                const added = leastAdditions(n, x, y);
                const distance = @popCount(added);
                for (result.rounds, 0..) |round, i| {
                    try equal(i < distance, round.classes[x] == round.classes[y]);
                }
                if (distance == 0) continue;
                var memory = std.heap.FixedBufferAllocator.init(&buffer);
                var w = (try q.separate(
                    memory.allocator(),
                    result.machine,
                    left,
                    right,
                    .{},
                )) orelse return error.MissingWitness;
                defer w.deinit();
                try equal(distance, w.actions.len);
                var atoms = added;
                for (w.actions) |a| {
                    try equal(2 * n + @ctz(atoms), a);
                    atoms &= atoms - 1;
                }
                try expect(policies(n, x | added) != policies(n, y | added));
            }
        }
    }
}

test "five bits implement every removal and lose a future addition" {
    var seen: [28]bool = @splat(false);
    for (0..64) |mask| {
        const code = try amendments.encode3(@intCast(mask));
        seen[code] = true;
        try equal(policies(3, mask), try amendments.view3(code));
        try equal(code == 0, policies(3, mask) == 0);
        if (code != 0) try equal(mask, try amendments.decode3(code));
        for (0..6) |a| {
            const after = try amendments.remove3(code, @intCast(a));
            try equal(try amendments.encode3(@intCast(mask & ~bit(a))), after);
        }
    }
    for (seen) |present| try expect(present);
    for (28..256) |code| try expectError(error.InvalidCode, amendments.decode3(@intCast(code)));
    try expectError(error.InvalidAtom, amendments.remove3(0, 6));
    try expectError(error.InvalidMask, amendments.encode3(64));

    try equal(try amendments.encode3(0), try amendments.encode3(5));
    var edit = try amendments.compile(alloc, 3, .edit, .{});
    defer edit.deinit();
    var w = (try q.separate(alloc, edit.machine, edit.classes[0], edit.classes[5], .{})).?;
    defer w.deinit();
    try std.testing.expectEqualSlices(u16, &.{10}, w.actions);
    try equal(0, policies(3, 16));
    try equal(1, policies(3, 21));
}

test "fixed demand probes require twice the reply count even with compressed storage" {
    for (1..5) |n| {
        var max: usize = 0;
        var singles: usize = 0;
        for (0..bit(2 * n)) |probe| {
            var covered: usize = 0;
            for (0..bit(n)) |f| {
                const policy = graph(n, f);
                for (0..2 * n) |i| {
                    if (policy & bit(i) == 0) continue;
                    if (probe & policy == probe and probe & (policy & ~bit(i)) != probe) {
                        covered += 1;
                    }
                }
            }
            const k = @popCount(probe);
            if (covered > 0) try equal(k * bit(n - k), covered);
            if (k == 1) singles += covered;
            max = @max(max, covered);
        }
        try equal(bit(n - 1), max);
        try equal(n * bit(n), singles);
        try equal(2 * n, singles / max);
    }
}

const same = d.State{ .sort = 0, .view = 7 };
const different = d.State{ .sort = 1, .view = 7 };
const states = [_]d.State{ same, same, same, same, different, same };
const edges = [_]d.Edge{
    .{ .output = 0, .target = 2 }, .{ .output = 0, .target = 0 },
    .{ .output = 0, .target = 3 }, .{ .output = 0, .target = 1 },
    .{ .output = 0, .target = 4 }, .{ .output = 8, .target = 2 },
    .{ .output = 0, .target = 0 }, .{ .output = 9, .target = 3 },
    .{ .output = 0, .target = 4 }, .{ .output = 0, .target = 4 },
    .{ .output = 0, .target = 2 }, .{ .output = 0, .target = 5 },
};
const source = d.Machine{ .action_count = 2, .states = &states, .edges = &edges };

fn expectTrace(left: u32, right: u32, expected: []const u16) !void {
    var w = (try q.separate(alloc, source, left, right, .{})) orelse return error.MissingWitness;
    defer w.deinit();
    try std.testing.expectEqualSlices(u16, expected, w.actions);
}

test "sort, output, empty suffix, lexical ties, and cyclic equivalence" {
    var result = try q.minimize(alloc, source, .{});
    defer result.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 0 }, result.classes);
    try expectTrace(0, 4, &.{});
    try expectTrace(3, 1, &.{1});
    try expectTrace(2, 3, &.{0});
    try expectTrace(1, 0, &.{ 0, 0 });
    try expect(try q.separate(alloc, source, 0, 5, .{}) == null);
    try expect(try q.separate(alloc, source, 0, 0, .{}) == null);
}

test "admission compares every source member, action, target and class" {
    var result = try q.minimize(alloc, source, .{});
    defer result.deinit();
    try q.verify(source, result.machine, result.classes);
    var changed = source;
    var altered = edges;
    changed.edges = &altered;
    altered[11].output = 1;
    try expectError(error.InvalidCertificate, q.verify(changed, result.machine, result.classes));
    altered[11] = .{ .output = 0, .target = 3 };
    try expectError(error.InvalidCertificate, q.verify(changed, result.machine, result.classes));
    altered[11].target = 6;
    try expectError(error.InvalidMachine, q.minimize(alloc, changed, .{}));
    try expectError(error.InvalidMachine, q.separate(alloc, changed, 0, 4, .{}));
    changed.edges = &.{};
    try expectError(error.InvalidMachine, q.minimize(alloc, changed, .{}));
    changed.action_count = 0;
    try expectError(error.InvalidCertificate, q.verify(changed, result.machine, result.classes));
    try expectError(error.InvalidCertificate, q.verify(source, source, result.classes));
    try expectError(
        error.InvalidCertificate,
        q.verify(source, result.machine, result.classes[0..5]),
    );
    try expectError(
        error.InvalidCertificate,
        q.verify(source, result.machine, &.{ 0, 1, 2, 3, 4, 6 }),
    );
    try expectError(error.InvalidMachine, q.separate(alloc, source, 6, 0, .{}));
    try expectError(
        error.InvalidMachine,
        q.minimize(alloc, .{ .action_count = 0, .states = &.{}, .edges = &.{} }, .{}),
    );
}

test "exhaustion cannot stand in for equivalence or a completed quotient" {
    const expired = std.atomic.Value(bool).init(true);
    for ([_]q.Limits{
        .{ .max_states = 5 },
        .{ .max_edges = 11 },
        .{ .max_work = 15 },
        .{ .max_frontier_bytes = 4 },
        .{ .max_proof_bytes = 3 },
        .{ .expired = &expired },
    }) |limits| {
        try expectError(error.Exhausted, q.minimize(alloc, source, limits));
        try expectError(error.Exhausted, q.separate(alloc, source, 0, 1, limits));
    }
    try expectError(error.Exhausted, q.separate(alloc, source, 0, 1, .{ .max_pairs = 1 }));
    const three_rounds = 3 * (@sizeOf(q.Round) + states.len * @sizeOf(u32));
    try expectError(
        error.Exhausted,
        q.minimize(alloc, source, .{ .max_proof_bytes = three_rounds - 1 }),
    );
    var exact = try q.minimize(alloc, source, .{ .max_proof_bytes = three_rounds });
    defer exact.deinit();
    var witness = (try q.separate(
        alloc,
        source,
        0,
        1,
        .{ .max_pairs = 2, .max_proof_bytes = 4 },
    )).?;
    defer witness.deinit();
    try std.testing.expectEqualSlices(u16, &.{ 0, 0 }, witness.actions);
    try expectError(error.Exhausted, amendments.compile(alloc, 4, .edit, .{ .max_states = 255 }));
    try expectError(error.Exhausted, amendments.compile(alloc, 4, .edit, .{ .max_edges = 4095 }));
    try expectError(error.InvalidDomain, amendments.compile(alloc, 0, .edit, .{}));
    try expectError(error.InvalidDomain, amendments.compile(alloc, 5, .edit, .{}));
}

const AllocationTrace = struct {
    live: usize = 0,
    events: std.ArrayList(struct { address: usize, live: usize }) = .empty,

    fn allocator(self: *AllocationTrace) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = acquire,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn acquire(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *AllocationTrace = @ptrCast(@alignCast(ctx));
        self.events.ensureUnusedCapacity(alloc, 1) catch return null;
        const p = alloc.rawAlloc(len, alignment, ra) orelse return null;
        self.live += len;
        self.events.appendAssumeCapacity(.{ .address = @intFromPtr(p), .live = self.live });
        return p;
    }

    fn release(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *AllocationTrace = @ptrCast(@alignCast(ctx));
        self.live -= bytes.len;
        alloc.rawFree(bytes, alignment, ra);
    }

    fn excludeRetained(self: *AllocationTrace, slice: anytype) !void {
        var events = std.mem.reverseIterator(self.events.items);
        while (events.nextPtr()) |event| {
            event.live -= std.mem.sliceAsBytes(slice).len;
            if (event.address == @intFromPtr(slice.ptr)) return;
        }
        return error.MissingAllocation;
    }

    fn expectPeakWithin(self: AllocationTrace, bytes: usize) !void {
        for (self.events.items) |event| {
            if (event.live <= bytes) continue;
            std.debug.print("expected at most {d} live bytes, found {d}\n", .{ bytes, event.live });
            return error.ExceededByteLimit;
        }
    }
};

test "two search pairs fit a 48-byte frontier even without remap" {
    var moves = [_]d.Edge{
        .{ .output = 0, .target = 1 },
        .{ .output = 0, .target = 2 },
        .{ .output = 0, .target = 2 },
    };
    const machine = d.Machine{ .action_count = 1, .states = states[0..3], .edges = &moves };
    var limits = q.Limits{ .max_pairs = 2, .max_frontier_bytes = 48, .max_proof_bytes = 0 };
    var trace = AllocationTrace{};
    defer trace.events.deinit(alloc);
    try expect(try q.separate(trace.allocator(), machine, 0, 1, limits) == null);
    try equal(0, trace.live);
    moves[2].output = 1;
    limits.max_proof_bytes = 4;
    var witness = (try q.separate(trace.allocator(), machine, 0, 1, limits)).?;
    defer witness.deinit();
    try std.testing.expectEqualSlices(u16, &.{ 0, 0 }, witness.actions);
    try equal(limits.max_proof_bytes, trace.live);
    try trace.excludeRetained(witness.actions);
    try trace.expectPeakWithin(limits.max_frontier_bytes);
    var storage: [52]u8 align(8) = undefined;
    for (0..storage.len) |available| {
        var limited = std.heap.FixedBufferAllocator.init(storage[0..available]);
        if (q.separate(limited.threadSafeAllocator(), machine, 0, 1, limits)) |found| {
            var saved = found.?;
            try std.testing.expectEqualSlices(u16, &.{ 0, 0 }, saved.actions);
            saved.deinit();
        } else |err| {
            try equal(error.OutOfMemory, err);
            try equal(0, limited.end_index);
        }
    }
    var region = std.heap.FixedBufferAllocator.init(&storage);
    for (0..3) |_| {
        var saved = (try q.separate(region.allocator(), machine, 0, 1, limits)).?;
        try std.testing.expectEqualSlices(u16, &.{ 0, 0 }, saved.actions);
        try equal(@as(usize, 4), region.end_index);
        saved.deinit();
        try equal(0, region.end_index);
    }
}

fn proofPeak(n: usize, rounds: usize) !void {
    const identical: [33]d.State = @splat(.{ .sort = 0, .view = 0 });
    var moves: [33]d.Edge = undefined;
    for (moves[0..n], 0..) |*edge, i| {
        edge.* = .{
            .output = @intFromBool(i == n - 1),
            .target = if (rounds == n and i + 1 < n) @intCast(i + 1) else 0,
        };
    }
    const machine = d.Machine{ .action_count = 1, .states = identical[0..n], .edges = moves[0..n] };
    const limits = q.Limits{
        .max_frontier_bytes = 3 * n * @sizeOf(u32),
        .max_proof_bytes = n * (@sizeOf(q.Round) + n * @sizeOf(u32)),
    };
    var trace = AllocationTrace{};
    defer trace.events.deinit(alloc);
    var result = try q.minimize(trace.allocator(), machine, limits);
    defer result.deinit();
    try equal(rounds, result.rounds.len);
    try q.verify(machine, result.machine, result.classes);
    const output = std.mem.sliceAsBytes(result.machine.states).len +
        std.mem.sliceAsBytes(result.machine.edges).len;
    try expect(trace.live - output <= limits.max_proof_bytes);
    try trace.excludeRetained(result.machine.states);
    try trace.excludeRetained(result.machine.edges);
    try trace.expectPeakWithin(limits.max_frontier_bytes + limits.max_proof_bytes);
}

test "adding the last proof round fits the budget without remap" {
    for (2..34) |n| try proofPeak(n, n);
}

test "returning a partially filled proof table fits the budget without remap" {
    for (3..34) |n| try proofPeak(n, 2);
}

test "refinement can retry after any work cutoff and release a completed proof" {
    const labels: [12]d.State = @splat(.{ .sort = 0, .view = 0 });
    var moves: [labels.len]d.Edge = undefined;
    var storage: [2048]u8 align(8) = undefined;
    for (1..labels.len + 1) |n| {
        for (moves[0..n], 0..) |*edge, i| {
            edge.* = .{
                .output = @intFromBool(i == n - 1),
                .target = @intCast(@min(i + 1, n - 1)),
            };
        }
        const raw = d.Machine{ .action_count = 1, .states = labels[0..n], .edges = moves[0..n] };
        const proof_bytes = n * (@sizeOf(q.Round) + n * @sizeOf(u32));
        var region = std.heap.FixedBufferAllocator.init(if (n == 2) storage[0..120] else &storage);
        const work_limit_max: u64 = 100_000;
        var converged = false;
        for (0..work_limit_max) |work| {
            var result = q.minimize(region.allocator(), raw, .{
                .max_work = work,
                .max_proof_bytes = proof_bytes,
                .max_frontier_bytes = n * 3 * @sizeOf(u32),
            }) catch |err| switch (err) {
                error.Exhausted => {
                    try equal(0, region.end_index);
                    continue;
                },
                else => return err,
            };
            try equal(n, result.rounds.len);
            try q.verify(raw, result.machine, result.classes);
            result.deinit();
            try equal(0, region.end_index);
            var again = try q.minimize(region.allocator(), raw, .{});
            again.deinit();
            try equal(0, region.end_index);
            converged = true;
            break;
        }
        try std.testing.expect(converged);
        for (1..5) |offset| {
            var prefixed = std.heap.FixedBufferAllocator.init(&storage);
            const prefix = try prefixed.allocator().alloc(u8, offset);
            defer prefixed.allocator().free(prefix);
            var result = try q.minimize(prefixed.allocator(), raw, .{});
            result.deinit();
            try equal(offset, prefixed.end_index);
        }
        for (0..storage.len) |bytes| {
            var limited = std.heap.FixedBufferAllocator.init(storage[0..bytes]);
            var result = q.minimize(limited.allocator(), raw, .{}) catch |err| switch (err) {
                error.OutOfMemory => {
                    try equal(0, limited.end_index);
                    continue;
                },
                else => return err,
            };
            result.deinit();
            try equal(0, limited.end_index);
            break;
        } else return error.OutOfMemory;
    }
}

fn allocationCheck(allocator: std.mem.Allocator) !void {
    var result = try amendments.compile(allocator, 3, .edit, .{});
    defer result.deinit();
    var w = (try q.separate(allocator, result.machine, 0, 1, .{})).?;
    defer w.deinit();
    try std.testing.expectEqualSlices(u16, &.{ 8, 10 }, w.actions);
}

test "allocation failure at every quotient and witness allocation leaves no partial result" {
    try std.testing.checkAllAllocationFailures(alloc, allocationCheck, .{});
}

fn unaryTrace(m: d.Machine, from: u32) [5]u32 {
    var trace: [5]u32 = undefined;
    var current = from;
    for (0..2) |i| {
        trace[2 * i] = m.states[current].view;
        trace[2 * i + 1] = m.edges[current].output;
        current = m.edges[current].target;
    }
    trace[4] = m.states[current].view;
    return trace;
}

test "all 1728 binary labelled unary transducers on three states" {
    var storage: [1024]u8 = undefined;
    for (0..1728) |index| {
        var labels: [3]d.State = undefined;
        var moves: [3]d.Edge = undefined;
        var digits = index;
        for (&labels, &moves) |*state, *move| {
            state.* = .{ .sort = 0, .view = @intCast(digits % 2) };
            move.* = .{ .output = @intCast(digits / 2 % 2), .target = @intCast(digits / 4 % 3) };
            digits /= 12;
        }
        const raw = d.Machine{ .action_count = 1, .states = &labels, .edges = &moves };
        var memory = std.heap.FixedBufferAllocator.init(&storage);
        var result = try q.minimize(memory.allocator(), raw, .{});
        defer result.deinit();
        for (0..3) |i| {
            for (0..i) |j| {
                const x = unaryTrace(raw, @intCast(i));
                const y = unaryTrace(raw, @intCast(j));
                const common = std.mem.indexOfDiff(u32, &x, &y);
                try equal(common == null, result.classes[i] == result.classes[j]);
                if (try q.separate(
                    memory.allocator(),
                    raw,
                    @intCast(i),
                    @intCast(j),
                    .{},
                )) |witness| {
                    var w = witness;
                    defer w.deinit();
                    const diff = common orelse return error.FalseSeparation;
                    try equal((diff + 1) / 2, w.actions.len);
                } else try expect(common == null);
            }
        }
    }
}

test "equivalent cycles need at most one link per joined state" {
    for ([_]usize{ 3, 7, 15, 31, 63, 127, 255, 511 }) |k| {
        const n = 2 * k + 1;
        const labels: [1023]d.State = @splat(.{ .sort = 0, .view = 0 });
        var moves: [1023]d.Edge = undefined;
        for (moves[0..n], 0..) |*edge, i| {
            const next = if (i < k) (i + 1) % k else k + (i + 1 - k) % (k + 1);
            edge.* = .{ .output = 0, .target = @intCast(next) };
        }
        const machine = d.Machine{
            .action_count = 1,
            .states = labels[0..n],
            .edges = moves[0..n],
        };
        const limits = q.Limits{ .max_work = 32 * n, .max_pairs = n - 1, .max_proof_bytes = 4 * k };
        try expect(try q.separate(alloc, machine, 0, @intCast(k), limits) == null);
        moves[k - 1].output = 1;
        moves[2 * k - 1].output = 1;
        var w = (try q.separate(alloc, machine, 0, @intCast(k), limits)) orelse
            return error.MissingWitness;
        defer w.deinit();
        try equal(2 * k, w.actions.len);
        for (w.actions) |action| try equal(0, action);
        var short = limits;
        short.max_proof_bytes -= 1;
        try expectError(error.Exhausted, q.separate(alloc, machine, 0, @intCast(k), short));
    }
}
