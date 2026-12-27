const std = @import("std");
const p = @import("praxis");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Order = p.law.context.Order;
const Answers = [6]?u32;
const Code = [3]u32;
const partitions = [_]Code{
    .{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 0 }, .{ 0, 1, 1 }, .{ 0, 1, 2 },
};

fn feasible(answers: Answers, code: Code) bool {
    for (answers, 0..) |value, i| {
        if (value == null) continue;
        for (answers[0..i], 0..) |other, j| {
            if (other == null or i % 2 != j % 2) continue;
            if (code[i / 2] == code[j / 2] and value != other) return false;
        }
    }
    return true;
}

fn kernel(answers: Answers, code: Code, order: Order) u64 {
    var pairs: u64 = 0;
    for (answers, 0..) |left, i| {
        if (left == null) continue;
        for (answers, 0..) |right, j| {
            if (right == null or (order == .joint and i % 2 != j % 2)) continue;
            if (code[i / 2] == code[j / 2]) pairs |= @as(u64, 1) << @intCast(i * answers.len + j);
        }
    }
    return pairs;
}

fn leastKernel(answers: Answers, order: Order) ?u64 {
    var required: u64 = 0;
    var candidates: [partitions.len]u64 = undefined;
    var count: usize = 0;
    for (partitions) |code| {
        if (!feasible(answers, code)) continue;
        candidates[count] = kernel(answers, code, order);
        required |= candidates[count];
        count += 1;
    }
    for (candidates[0..count]) |candidate| {
        if (candidate == required) return candidate;
    }
    return null;
}

fn checkWitness(answers: Answers, order: Order, witness: anytype) !void {
    const path = witness.path;
    try expect(path.len >= 3 and witness.column < 2);
    for (path) |row| try expect(row < 3);
    const left = answers[2 * path[0] + witness.column] orelse return error.UnreachableLeft;
    const right = answers[2 * path[path.len - 1] + witness.column] orelse
        return error.UnreachableRight;
    try expect(left != right);
    for (path[1..], 0..) |b, step| {
        const a = path[step];
        try expect(a != b);
        var code: Code = undefined;
        for (&code, 0..) |*message, x| message.* = try witness.encode(step, x);
        try expect(feasible(answers, code));
        try equal(code[a], code[b]);
        for (code, 0..) |message, x| try equal(x == a or x == b, message == code[a]);
        if (order == .joint) {
            try expect(kernel(answers, code, .joint) != kernel(answers, .{ 0, 1, 2 }, .joint));
        }
    }
}

test "§3.4 both orders agree with all five partitions on 512 partial Boolean tables" {
    const rows = [_][2]?u32{
        .{ null, 0 }, .{ null, 1 }, .{ 0, null }, .{ 1, null },
        .{ 0, 0 },    .{ 0, 1 },    .{ 1, 0 },    .{ 1, 1 },
    };
    for ([_]Order{ .payload, .joint }, [_]usize{ 96, 24 }) |order, expected| {
        var missing: usize = 0;
        for (0..512) |i| {
            const answers = rows[i / 64] ++ rows[i / 8 % 8] ++ rows[i % 8];
            errdefer std.debug.print(
                "order {s}, table {d}: {any}\n",
                .{ @tagName(order), i, answers },
            );
            var limits = p.data.DerivationLimits{};
            var solution = try p.compiler.context.compileSupport(
                std.testing.allocator,
                .{ .columns = 2, .answers = &answers },
                order,
                &limits,
            );
            defer solution.deinit();
            var code: Code = undefined;
            for (&code, 0..) |*message, x| message.* = try solution.table.encode(x);
            try expect(feasible(answers, code));
            for (answers, 0..) |answer, world| {
                const value = answer orelse continue;
                try equal(value, try solution.table.decode(code[world / 2], world % 2));
            }
            const least = leastKernel(answers, order);
            switch (solution.result) {
                .least => try equal(
                    least orelse return error.SpuriousLeast,
                    kernel(answers, code, order),
                ),
                .no_least => |witness| {
                    try expect(least == null);
                    try checkWitness(answers, order, witness);
                    missing += 1;
                },
            }
        }
        try equal(expected, missing);
    }
}

const d = p.data;
const compile = p.compiler.context.compileSupport;
const verify = p.compiler.context.verifySupport;
const alloc = std.testing.allocator;
const reject = std.testing.expectError;
const example = p.law.context.Support{ .columns = 2, .answers = &.{ 0, 0, 0, null, 0, 1 } };

test "§3.4 supported joint views, payload views and filling a missing observation differ" {
    var limits = d.DerivationLimits{};
    var obstruction = try compile(alloc, example, .joint, &limits);
    defer obstruction.deinit();
    try expect(obstruction.result == .no_least);
    const witness = obstruction.result.no_least;
    try reject(error.InvalidStep, witness.encode(witness.path.len - 1, 0));
    try reject(error.InvalidRow, witness.encode(0, 3));
    if (@bitSizeOf(usize) > 32) {
        const last = std.math.maxInt(u32);
        const wide = d.context.Witness{ .rows = last + 2, .path = &.{ 0, 1, 2 }, .column = 0 };
        try equal(last, try wide.encode(0, last));
        try reject(error.InvalidRow, wide.encode(0, last + 1));
        try reject(error.InvalidStep, wide.encode(2, last + 1));
    }
    try reject(
        error.InvalidCertificate,
        verify(alloc, example, obstruction.table, .joint, .least, &limits),
    );
    var wrong = witness;
    wrong.column = example.columns;
    try reject(
        error.InvalidCertificate,
        verify(alloc, example, obstruction.table, .joint, .{ .no_least = wrong }, &limits),
    );
    wrong.column = 0;
    try reject(
        error.InvalidCertificate,
        verify(alloc, example, obstruction.table, .joint, .{ .no_least = wrong }, &limits),
    );
    wrong = witness;
    wrong.path = &.{ 0, 2, 1 };
    try reject(
        error.InvalidCertificate,
        verify(alloc, example, obstruction.table, .joint, .{ .no_least = wrong }, &limits),
    );
    var filled = try compile(
        alloc,
        .{ .columns = 2, .answers = &.{ 0, 0, 0, 0, 0, 1 } },
        .joint,
        &limits,
    );
    defer filled.deinit();
    try expect(filled.result == .least);
    const disjoint = p.law.context.Support{
        .columns = 2,
        .answers = &.{ 0, null, null, 0, 1, null },
    };
    var joint = try compile(alloc, disjoint, .joint, &limits);
    defer joint.deinit();
    try expect(joint.result == .least);
    try reject(
        error.InvalidCertificate,
        verify(alloc, disjoint, joint.table, .payload, .least, &limits),
    );
    var payload = try compile(alloc, disjoint, .payload, &limits);
    defer payload.deinit();
    try expect(payload.result == .no_least);
    try reject(
        error.InvalidCertificate,
        verify(alloc, disjoint, payload.table, .joint, payload.result, &limits),
    );
}

test "§3.4 erased row observations persist exactly where some row supports the message" {
    var limits = d.DerivationLimits{};
    var cells = [_]?u32{ 42, 8, 42, null, 99, null };
    var issued = try compile(alloc, .{ .columns = 2, .answers = &cells }, .payload, &limits);
    defer issued.deinit();
    @memset(&cells, null);
    const table = issued.table;
    const code = try table.encode(1);
    try equal(try table.encode(0), code);
    try equal(8, try table.decode(code, 1));
    try reject(error.UnreachableInput, table.decode(try table.encode(2), 1));
    try reject(error.InvalidRow, table.encode(3));
    try reject(error.InvalidColumn, table.decode(code, 2));
    try reject(error.InvalidMessage, table.decode(2, 0));
}

fn load(a: std.mem.Allocator) !void {
    var limits = d.DerivationLimits{};
    var answer = try compile(a, example, .payload, &limits);
    defer answer.deinit();
    try expect(answer.result == .no_least);
}

test "§10.3 exact boundaries, malformed support and failure cleanup" {
    try std.testing.checkAllAllocationFailures(alloc, load, .{});
    var bytes: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(bytes[1..]);
    try load(fixed.allocator());
    try equal(0, fixed.end_index);
    var limits = d.DerivationLimits{};
    try reject(
        error.InvalidSupport,
        compile(alloc, .{ .columns = 2, .answers = &.{ 0, 0, 0 } }, .payload, &limits),
    );
    try reject(
        error.InvalidSupport,
        compile(alloc, .{ .columns = 2, .answers = &.{ 0, 0, null, null } }, .payload, &limits),
    );
    const start = limits.max_work;
    var issued = try compile(alloc, example, .payload, &limits);
    defer issued.deinit();
    var exact = d.DerivationLimits{
        .max_work = start - limits.max_work,
        .max_states = 3,
        .max_pairs = 3,
        .max_edges = 6,
        .max_frontier_bytes = 24,
        .max_proof_bytes = 12,
    };
    const fields = .{
        "max_work",
        "max_states",
        "max_pairs",
        "max_edges",
        "max_frontier_bytes",
        "max_proof_bytes",
    };
    inline for (fields) |field| {
        var short = exact;
        @field(short, field) -= 1;
        try reject(error.Exhausted, compile(alloc, example, .payload, &short));
    }
    var final = try compile(alloc, example, .payload, &exact);
    defer final.deinit();
    try equal(0, exact.max_work);
}

test "§3.4 every edge on a long obstruction path is individually feasible" {
    const chain = [_]usize{ 0, 3, 2, 4, 1 };
    var cells: [5 * 7]?u32 = @splat(null);
    for (0..5) |x| cells[7 * x] = 7;
    var column: usize = 1;
    for (chain, 0..) |x, i| {
        for (chain[@min(i + 2, chain.len)..]) |y| {
            cells[7 * x + column] = 12;
            cells[7 * y + column] = 13;
            column += 1;
        }
    }
    var limits = d.DerivationLimits{};
    var solution = try compile(alloc, .{ .columns = 7, .answers = &cells }, .joint, &limits);
    defer solution.deinit();
    try expect(solution.result == .no_least);
    const proof = solution.result.no_least;
    try equal(5, proof.path.len);
    for (proof.path[1..], 0..) |next, i| {
        const a = proof.path[i];
        try equal(try proof.encode(i, a), try proof.encode(i, next));
        for (0..7) |side| {
            const left = cells[7 * a + side] orelse continue;
            const right = cells[7 * next + side] orelse continue;
            try equal(left, right);
        }
    }
}

test "§10.3 verification observes expiration during scratch release even for wide rows" {
    var cells: [4097]?u32 = @splat(null);
    for ([_]usize{ 1, 255, 256, 257, 4097 }) |width| {
        cells[width - 1] = 1;
        defer cells[width - 1] = null;
        const source = p.law.context.Support{ .columns = width, .answers = cells[0..width] };
        var budget = d.DerivationLimits{};
        var solution = try compile(alloc, source, .joint, &budget);
        defer solution.deinit();
        var timer = @import("oracle").ExpireOnFree{};
        var limits = d.DerivationLimits{ .expired = &timer.signal };
        try reject(
            error.Exhausted,
            verify(timer.allocator(), source, solution.table, .joint, solution.result, &limits),
        );
        try expect(timer.signal.load(.monotonic));
        try verify(alloc, source, solution.table, .joint, solution.result, &budget);
    }
}

test "§10.3 insufficient first work and frontier fail before requesting storage" {
    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var limits = d.DerivationLimits{ .max_work = 1 + example.answers.len };
    try reject(error.Exhausted, compile(fail.allocator(), example, .payload, &limits));
    limits = .{ .max_frontier_bytes = 23 };
    try reject(error.Exhausted, compile(fail.allocator(), example, .payload, &limits));
    try expect(!fail.has_induced_failure);
}

test "§10.3 each support stage must fund its scans before requesting storage" {
    // The three-row case needs labels, traversal, decoder, path and finally
    // independent checking. Stop short before each allocation in turn.
    for ([_]u64{ 10, 10, 42, 48, 78 }, 0..) |work, index| {
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        var limits = d.DerivationLimits{ .max_work = work };
        try reject(error.Exhausted, compile(fail.allocator(), example, .payload, &limits));
        try expect(!fail.has_induced_failure);
    }
    var exact = d.DerivationLimits{ .max_work = 79 };
    var solution = try compile(alloc, example, .payload, &exact);
    defer solution.deinit();
    try equal(0, exact.max_work);
    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var short = d.DerivationLimits{ .max_work = 31 };
    try reject(
        error.Exhausted,
        verify(fail.allocator(), example, solution.table, .payload, solution.result, &short),
    );
    try expect(!fail.has_induced_failure);
}

test "§3.4 one checked message needs no witness storage or pair comparisons" {
    const cells: [1024]?u32 = @splat(42);
    const source = p.law.context.Support{ .columns = 1, .answers = &cells };
    var labels: [1024]u32 = @splat(0);
    const table = d.context.SupportTable{ .columns = 1, .labels = &labels, .answers = &.{42} };
    for ([_]Order{ .payload, .joint }) |order| {
        var limits = d.DerivationLimits{ .max_work = 2052, .max_frontier_bytes = 1 };
        try verify(alloc, source, table, order, .least, &limits);
        try equal(0, limits.max_work);
        limits = .{ .max_work = 2051 };
        try reject(error.Exhausted, verify(alloc, source, table, order, .least, &limits));
        limits = .{ .max_frontier_bytes = 0 };
        try reject(error.Exhausted, verify(alloc, source, table, order, .least, &limits));
        labels[1023] = 1;
        defer labels[1023] = 0;
        limits = .{};
        try reject(error.InvalidCertificate, verify(alloc, source, table, order, .least, &limits));
    }
}

test "§10.3 checking a conflict pays for the distinguishing prefix" {
    var cells = [_]?u32{ 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 };
    const source = p.law.context.Support{ .columns = 5, .answers = &cells };
    const table = d.context.SupportTable{ .columns = 5, .labels = &.{ 0, 1 }, .answers = &cells };
    var limits = d.DerivationLimits{ .max_work = 44 };
    try verify(alloc, source, table, .payload, .least, &limits);
    try equal(0, limits.max_work);
    std.mem.swap(?u32, &cells[5], &cells[9]);
    limits = .{ .max_work = 47 };
    try reject(error.Exhausted, verify(alloc, source, table, .payload, .least, &limits));
    limits = .{ .max_work = 48 };
    try verify(alloc, source, table, .payload, .least, &limits);
    try equal(0, limits.max_work);
}

test "§10.3 only the pairs needed by the submitted proof count toward verification" {
    const cells: [1449]?u32 = @splat(42);
    const labels: [1449]u32 = @splat(0);
    const source = p.law.context.Support{ .columns = 1, .answers = &cells };
    const table = d.context.SupportTable{ .columns = 1, .labels = &labels, .answers = &.{42} };
    var limits = d.DerivationLimits{ .max_pairs = 0, .max_frontier_bytes = 1, .max_work = 2902 };
    try verify(alloc, source, table, .joint, .least, &limits);
    try equal(0, limits.max_work);

    const split = p.law.context.Support{ .columns = 1, .answers = &.{ 0, 1 } };
    for ([_]u64{ 10, 10, 23 }, 0..) |work, index| {
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = index });
        limits = .{ .max_work = work };
        try reject(error.Exhausted, compile(fail.allocator(), split, .payload, &limits));
        try expect(!fail.has_induced_failure);
    }
    limits = .{ .max_pairs = 1, .max_work = 24 };
    var solution = try compile(alloc, split, .payload, &limits);
    defer solution.deinit();
    try equal(0, limits.max_work);
    limits = .{ .max_pairs = 0 };
    try reject(error.Exhausted, verify(alloc, split, solution.table, .payload, .least, &limits));
}

test "§10.3 the shortest obstruction can cost less than any completed least table" {
    var cells: [20]?u32 = @splat(0);
    cells[2] = 1;
    for (2..10) |i| cells[2 * i] = null;
    const source = p.law.context.Support{ .columns = 2, .answers = &cells };
    for ([_]Order{ .joint, .payload }) |order| {
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        var limits = d.DerivationLimits{ .max_work = 298 };
        try reject(error.Exhausted, compile(fail.allocator(), source, order, &limits));
        try expect(!fail.has_induced_failure);
        limits = .{ .max_work = 299, .max_pairs = 45 };
        var solution = try compile(alloc, source, order, &limits);
        defer solution.deinit();
        try equal(0, limits.max_work);
        try equal(3, solution.result.no_least.path.len);
        limits = .{ .max_pairs = 2 };
        try reject(
            error.Exhausted,
            verify(fail.allocator(), source, solution.table, order, solution.result, &limits),
        );
        try expect(!fail.has_induced_failure);
        limits = .{ .max_pairs = 3 };
        try verify(alloc, source, solution.table, order, solution.result, &limits);
    }
}

test "§10.3 equal message counts can require different proof work before allocation" {
    // Both partitions need six pair tests. Only cross-message pairs need
    // a column probe, four for a 2+2 split and three for a 3+1 split.
    const inputs = [_][4]?u32{ .{ 0, 0, 1, 1 }, .{ 0, 0, 0, 1 } };
    for (&inputs, [_]u64{ 4, 3 }) |*answers, probes| {
        const source = p.law.context.Support{ .columns = 1, .answers = answers };
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 2 });
        var limits = d.DerivationLimits{ .max_work = 60 + probes - 1 };
        try reject(error.Exhausted, compile(fail.allocator(), source, .payload, &limits));
        try expect(!fail.has_induced_failure);
        limits = .{ .max_work = 60 + probes };
        var sol = try compile(alloc, source, .payload, &limits);
        defer sol.deinit();
        try equal(0, limits.max_work);
        fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        // Any split across two reachable messages needs at least three
        // column probes. A smaller budget rules out both shapes at once.
        limits = .{ .max_work = 22 };
        try reject(
            error.Exhausted,
            verify(fail.allocator(), source, sol.table, .payload, sol.result, &limits),
        );
        try equal(16, limits.max_work);
        limits = .{ .max_work = 20 + probes - 1 };
        try reject(
            error.Exhausted,
            verify(fail.allocator(), source, sol.table, .payload, sol.result, &limits),
        );
        try expect(!fail.has_induced_failure);
        limits = .{ .max_work = 20 + probes };
        try verify(alloc, source, sol.table, .payload, sol.result, &limits);
        try equal(0, limits.max_work);
    }
}

test "§10.3 check dimensions and every supplied row before comparing any pairs" {
    const source = p.law.context.Support{ .columns = 2, .answers = &.{ 0, 1, 0, 2, 0, 3 } };
    const table = d.context.SupportTable{
        .columns = 2,
        .labels = &.{ 0, 1, 2 },
        .answers = source.answers,
    };
    var control = d.DerivationLimits{};
    try verify(alloc, source, table, .payload, .least, &control);
    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    for ([_]usize{ 0, 1, 3 }) |columns| {
        var wrong = table;
        wrong.columns = columns;
        var limits = d.DerivationLimits{ .max_work = source.answers.len + 2, .max_pairs = 0 };
        try reject(
            error.InvalidCertificate,
            verify(fail.allocator(), source, wrong, .payload, .least, &limits),
        );
    }
    for ([_]Order{ .payload, .joint }) |order| {
        const scan = d.DerivationLimits{ .max_work = source.answers.len + 1, .max_pairs = 0 };
        var limits = scan;
        var wrong = table;
        wrong.labels = &.{ 0, 1, 3 };
        try reject(
            error.InvalidCertificate,
            verify(fail.allocator(), source, wrong, order, .least, &limits),
        );
        wrong = table;
        wrong.answers = &.{ 0, 1, 0, 2, 0, null };
        limits = scan;
        try reject(
            error.InvalidCertificate,
            verify(fail.allocator(), source, wrong, order, .least, &limits),
        );
        const empty = p.law.context.Support{
            .columns = 2,
            .answers = &.{ 0, 1, 0, 2, null, null },
        };
        limits = scan;
        try reject(
            error.InvalidSupport,
            verify(fail.allocator(), empty, table, order, .least, &limits),
        );

        const sparse = p.law.context.Support{ .columns = 2, .answers = &.{ null, 1, 0, 2, 0, 3 } };
        wrong.labels = &.{ 2, 0, 1 };
        wrong.answers = &.{ 0, 2, 0, 3, 42, 1 };
        limits = scan;
        try reject(
            error.InvalidCertificate,
            verify(fail.allocator(), sparse, wrong, order, .least, &limits),
        );
    }
    try expect(!fail.has_induced_failure);
}

test "§10.3 shared messages accept only answers supplied by a peer" {
    const source = p.law.context.Support{ .columns = 2, .answers = &.{ null, 0, 42, 0, null, 1 } };
    var table = d.context.SupportTable{
        .columns = 2,
        .labels = &.{ 1, 1, 0 },
        .answers = &.{ null, 1, 42, 0 },
    };
    for ([_]Order{ .payload, .joint }) |order| {
        // 22 units for the scans, 3 pairs and at most 4 column probes.
        for ([_]u64{ 29, 30, 31 }) |budget| {
            var limits = d.DerivationLimits{ .max_work = budget };
            try verify(alloc, source, table, order, .least, &limits);
            try equal(budget - 29, limits.max_work);
        }
        var limits = d.DerivationLimits{ .max_work = 28 };
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try reject(
            error.Exhausted,
            verify(fail.allocator(), source, table, order, .least, &limits),
        );
        try expect(!fail.has_induced_failure);

        const original = table.answers;
        defer table.answers = original;
        table.answers = &.{ 42, 1, 42, 0 };
        for ([_]u64{ 29, 30, 31 }) |budget| {
            limits = .{ .max_work = budget };
            try reject(
                error.InvalidCertificate,
                verify(alloc, source, table, order, .least, &limits),
            );
            try expect(budget - limits.max_work <= 22);
        }
    }
}
