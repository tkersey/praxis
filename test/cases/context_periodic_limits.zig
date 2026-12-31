const std = @import("std");
const p = @import("praxis");
const c = p.data.context.periodic;
const compiler = p.compiler.context;
const Limits = p.data.DerivationLimits;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;
const source = c.Source{
    .sites = &.{ .{ .width = 1, .down = false }, .{ .width = 0, .grant = 1 } },
    .initial = 0,
};

fn sizes(proof: c.Proof) Limits {
    var pairs: usize = 0;
    var edges: usize = 0;
    for (proof.layers) |layer| {
        pairs += layer.rows.len;
        for (layer.rows) |row| edges += row.len;
    }
    return .{
        .max_states = proof.cells.len,
        .max_pairs = pairs,
        .max_edges = edges,
        .max_proof_bytes = proof.layers.len * @sizeOf(c.Layer) + pairs * @sizeOf([]const u32) +
            edges * @sizeOf(u32) + proof.cells.len * @sizeOf(c.Cell),
    };
}

const Trial = struct {
    pass: enum { propose, verify, compile },
    proof: c.Proof,

    fn run(self: Trial, a: std.mem.Allocator, limits: *Limits) !void {
        if (self.pass == .propose) {
            var proposal = try compiler.proposePeriodic(a, source, limits);
            defer proposal.deinit();
            return std.testing.expectEqualDeep(self.proof, proposal.proof);
        }
        var machine = if (self.pass == .verify)
            try compiler.verifyPeriodic(a, source, self.proof, limits)
        else
            try compiler.compilePeriodic(a, source, limits);
        defer machine.deinit(a);
        try equal(2, machine.entries.len);
        for (machine.entries, 0..) |entry, flag| {
            var run_state = p.run.context.Periodic{ .cells = machine.cells, .state = entry };
            try equal(null, try run_state.step(.ret));
            try equal(flag, (try run_state.step(.read)).?);
        }
    }

    fn measure(self: Trial, bytes: []u8, budget: Limits) !u64 {
        var limits = budget;
        var region = std.heap.FixedBufferAllocator.init(bytes);
        const result = self.run(region.allocator(), &limits);
        try equal(0, region.end_index);
        try result;
        return budget.max_work - limits.max_work;
    }

    fn check(self: Trial) !u64 {
        var buffer: [4097]u8 align(8) = undefined;
        var bytes: []u8 = buffer[1..];
        var at = sizes(self.proof);
        at.max_work = try self.measure(bytes, at);
        inline for (.{ true, false }) |physical| {
            var low: usize = 0;
            var high: usize = if (physical) bytes.len else at.max_frontier_bytes;
            while (high - low > 1) {
                const mid = low + (high - low) / 2;
                var limits = at;
                if (!physical) limits.max_frontier_bytes = mid;
                const memory = if (physical) bytes[0..mid] else bytes;
                if (self.measure(memory, limits)) |used| {
                    try equal(at.max_work, used);
                    high = mid;
                } else |err| {
                    try equal(if (physical) error.OutOfMemory else error.Exhausted, err);
                    low = mid;
                }
            }
            if (physical) bytes = bytes[0..high] else at.max_frontier_bytes = high;
        }
        try fails(error.OutOfMemory, self.measure(bytes[0 .. bytes.len - 1], at));
        const fields = .{ "max_pairs", "max_edges", "max_states", "max_proof_bytes" };
        inline for (fields ++ .{ "max_frontier_bytes", "max_work" }) |field| {
            var short = at;
            @field(short, field) -= 1;
            try fails(error.Exhausted, self.measure(bytes, short));
        }
        try equal(at.max_work, try self.measure(bytes, at));
        return at.max_work;
    }
};

test "§17.2 the builder and checker each fit exactly and share work in compilation" {
    var limits = Limits{};
    var proposal = try compiler.proposePeriodic(alloc, source, &limits);
    defer proposal.deinit();
    var trial = Trial{ .pass = .propose, .proof = proposal.proof };
    const built = try trial.check();
    trial.pass = .verify;
    const checked = try trial.check();
    trial.pass = .compile;
    try std.testing.expect(try trial.check() >= built + checked);
}

test "§9.6 a separating client needs both space and work through the last read" {
    var limits = Limits{};
    var m = try compiler.compilePeriodic(alloc, source, &limits);
    defer m.deinit(alloc);
    const a = m.entries[0];
    const b = m.entries[1];
    const distinguish = compiler.distinguishPeriodic;
    const expected = [_]c.Step{ .ret, .read };
    var scratch: [expected.len]c.Step = undefined;
    var at = Limits{ .max_work = expected.len };
    var short = Limits{ .max_work = expected.len - 1 };
    try fails(error.Exhausted, distinguish(m.cells, a, b, &scratch, &short));
    try fails(error.Exhausted, distinguish(m.cells, a, b, scratch[0..1], &limits));
    const word = (try distinguish(m.cells, a, b, &scratch, &at)).?;
    try std.testing.expectEqualSlices(c.Step, &expected, word);
    try equal(0, at.max_work);
}

test "§17.2 reject excessive width and nested depth before allocating the product" {
    var region = std.heap.FixedBufferAllocator.init(&.{});
    const a = region.allocator();
    const proof = c.Proof{ .cells = &.{}, .layers = &.{} };
    for ([_]c.Source{
        .{ .sites = &.{ .{ .width = 255 }, .{ .width = 0 } }, .initial = 0 },
        .{ .sites = &.{.{ .width = 0 }}, .initial = 255 },
        .{ .sites = &.{ .{ .width = 1 }, .{ .width = 0, .grant = 255 } }, .initial = 0 },
    }) |oversized| {
        var limits = Limits{};
        try fails(error.Exhausted, compiler.proposePeriodic(a, oversized, &limits));
        try fails(error.Exhausted, compiler.verifyPeriodic(a, oversized, proof, &limits));
        try fails(error.Exhausted, compiler.compilePeriodic(a, oversized, &limits));
    }
}
