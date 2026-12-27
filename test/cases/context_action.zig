const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle").late;
const Late = p.run.context.Late;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;
const source = p.law.context.Late{ .tables = &.{59} };

fn append(start: Late, word: []const u8) !Late {
    var state = start;
    for (word) |letter| try state.push(if (letter == 'a') .a else .b);
    return state;
}

fn restored(plan: *const p.run.context.LatePlan, state: Late) !Late {
    var bytes: [p.run.cut_size]u8 = undefined;
    return Late.restore(plan, try state.freeze(&bytes));
}

test "§7.3 table 59 promised join separates five actions by context and composes every triple" {
    const words = [_][]const u8{ "", "a", "b", "aa", "ab" };
    var limits: p.data.DerivationLimits = .{};
    const joined = blk: {
        var image = try p.compiler.context.compileLateJoin(alloc, source, &limits);
        defer image.deinit();
        const raw = try p.check.admit(alloc, image.bytes, image.expected.identity, .{});
        defer raw.deinit();
        try equal(words.len + 1, raw.machine().states.len);
        break :blk try p.run.context.admitLateJoin(
            alloc,
            image.bytes,
            image.expected,
            .{},
            &limits,
        );
    };
    defer joined.deinit();

    const empty = Late.initial(joined.plan);
    var states: [words.len]Late = undefined;
    for (&states, words) |*state, word| {
        state.* = try restored(joined.plan, try append(empty, word));
    }
    try equal(2, joined.index.maxLength());
    var scratch: [2]u8 = undefined;
    var signatures: [words.len]u32 = @splat(0);
    for (states, 0..) |left, i| {
        for (states, 0..) |middle, j| {
            const pair = try left.join(middle, joined.index, &scratch);
            try equal(try append(left, words[j]), pair);
            const saved = try restored(joined.plan, pair);
            try equal(pair, saved);
            for (states, 0..) |right, k| {
                const result = try saved.join(right, joined.index, &scratch);
                const suffix = try middle.join(right, joined.index, &scratch);
                try equal(result, try left.join(suffix, joined.index, &scratch));
                try equal(try append(pair, words[k]), result);

                var buf: [6]u8 = undefined;
                const word = try std.fmt.bufPrint(
                    &buf,
                    "{s}{s}{s}",
                    .{ words[i], words[j], words[k] },
                );
                var trial = result;
                const answer = try trial.finish(0);
                try equal(oracle.scan(2, 59, word).matches >= 2, answer);
                if (answer) signatures[j] |= @as(u32, 1) << @intCast(i * words.len + k);
                var ended = try restored(joined.plan, trial);
                try reject(error.Finished, ended.finish(0));
                try reject(error.Finished, ended.join(empty, joined.index, &scratch));
                try reject(error.Finished, empty.join(ended, joined.index, &scratch));
            }
        }
    }
    for (signatures, 0..) |signature, i| {
        for (signatures[0..i]) |earlier| try std.testing.expect(signature != earlier);
    }
}

test "§§7.3–4 online and promised table 59 bind different observations to different cuts" {
    var limits: p.data.DerivationLimits = .{};
    var online = try p.compiler.context.compileLate(alloc, source, &limits);
    defer online.deinit();
    var action = try p.compiler.context.compileLateJoin(alloc, source, &limits);
    defer action.deinit();
    var binding = std.crypto.hash.sha2.Sha256.init(.{});
    binding.update("Praxis/LateJoin/1\x00");
    binding.update(&.{ 2, 2, 0, 0, 0, 2, 1, 0, 0, 0, 3, 2, 3, 0 });
    const expected = binding.finalResult();
    try equal(expected, action.expected.identity.binding);
    try std.testing.expect(!std.mem.eql(u8, &expected, &online.expected.binding));
    try reject(
        error.WrongPlan,
        p.run.context.admitLateJoin(alloc, online.bytes, action.expected, .{}, &limits),
    );
    try reject(error.WrongPlan, p.run.context.admitLate(alloc, action.bytes, online.expected, .{}));

    const plain = try p.run.context.admitLate(alloc, online.bytes, online.expected, .{});
    defer plain.deinit();
    const joined = try p.run.context.admitLateJoin(
        alloc,
        action.bytes,
        action.expected,
        .{},
        &limits,
    );
    defer joined.deinit();
    const plain_a = try append(Late.initial(plain), "a");
    try equal(plain_a, try append(Late.initial(plain), "b"));
    try reject(error.JoinUnsupported, plain.prepareJoin(alloc, &limits));
    const a = try append(Late.initial(joined.plan), "a");
    const b = try append(Late.initial(joined.plan), "b");
    try reject(error.WrongPlan, restored(plain, a));
    try reject(error.WrongPlan, restored(joined.plan, plain_a));
    var scratch: [2]u8 = undefined;
    try reject(error.WrongPlan, b.join(plain_a, joined.index, &scratch));
    try reject(error.WrongPlan, plain_a.join(b, joined.index, &scratch));
    var ba = try b.join(a, joined.index, &scratch);
    var bb = try b.join(b, joined.index, &scratch);
    try equal(true, try ba.finish(0));
    try equal(false, try bb.finish(0));
}

test "§7.3 the caller can still choose an ordinal after two chunks join" {
    var limits: p.data.DerivationLimits = .{};
    var image = try p.compiler.context.compileLateJoin(
        alloc,
        .{ .tables = &.{ 179, 59, 179 } },
        &limits,
    );
    defer image.deinit();
    const joined = try p.run.context.admitLateJoin(
        alloc,
        image.bytes,
        image.expected,
        .{},
        &limits,
    );
    defer joined.deinit();
    const empty = Late.initial(joined.plan);
    const a = try append(empty, "a");
    const b = try append(empty, "b");
    var scratch: [2]u8 = undefined;
    const ab = try a.join(b, joined.index, &scratch);
    const ba = try b.join(a, joined.index, &scratch);
    for ([_]bool{ true, false, true }, 0..) |answer, ordinal| {
        var forward = try restored(joined.plan, ab);
        var reverse = try restored(joined.plan, ba);
        try reject(error.InvalidSelector, forward.finish(3));
        try equal(answer, try forward.finish(@intCast(ordinal)));
        try equal(!answer, try reverse.finish(@intCast(ordinal)));
    }
}

fn compileAndAdmit(a: std.mem.Allocator) !void {
    var limits = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLateJoin(a, source, &limits);
    defer image.deinit();
    const joined = try p.run.context.admitLateJoin(a, image.bytes, image.expected, .{}, &limits);
    defer joined.deinit();
    const b = try append(Late.initial(joined.plan), "b");
    var scratch: [1]u8 = undefined;
    var bb = try b.join(b, joined.index, &scratch);
    try equal(false, try bb.finish(0));
}

test "§§7.3, 10.3 growth from four classes to five stays inside one shared budget" {
    try std.testing.checkAllAllocationFailures(alloc, compileAndAdmit, .{});
    var storage: [16384]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(storage[1..]);
    try compileAndAdmit(fixed.allocator());
    try equal(0, fixed.end_index);
    const compile = p.compiler.context.compileLateJoin;
    var budget = p.data.DerivationLimits{};
    const before = budget.max_work;
    var baseline = try compile(alloc, source, &budget);
    defer baseline.deinit();
    var at = p.data.DerivationLimits{
        .max_work = before - budget.max_work,
        .max_frontier_bytes = baseline.report.frontier_bytes,
        .max_proof_bytes = baseline.report.proof_bytes,
    };
    const frontier = at.max_frontier_bytes;
    inline for (.{ "max_work", "max_frontier_bytes", "max_proof_bytes" }) |field| {
        var short = at;
        @field(short, field) -= 1;
        const capacity = short.max_frontier_bytes;
        try reject(error.Exhausted, compile(alloc, source, &short));
        try equal(capacity, short.max_frontier_bytes);
    }
    var exact = try compile(alloc, source, &at);
    defer exact.deinit();
    try equal(0, at.max_work);
    try equal(frontier, at.max_frontier_bytes);
    try std.testing.expectEqualSlices(u8, baseline.bytes, exact.bytes);
}

test "§7.3 a compatible family keeps its compact machine under a separate promise" {
    var tables: [256]u8 = undefined;
    for (&tables, 0..) |*id, i| id.* = @intCast(i);
    var limits = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLateJoin(alloc, .{ .tables = &tables }, &limits);
    defer image.deinit();
    try equal(2928, image.report.states);
    try equal(6_061_060, image.bytes.len);
    const joined = try p.run.context.admitLateJoin(
        alloc,
        image.bytes,
        image.expected,
        .{},
        &limits,
    );
    defer joined.deinit();
    try equal(17, joined.index.maxLength());
}

test "§7.3 every two-control table admits promised operation across splits through six letters" {
    for (0..256) |id| {
        const table: u8 = @intCast(id);
        errdefer std.debug.print("classifier {d}\n", .{id});
        var limits = p.data.DerivationLimits{};
        var image = try p.compiler.context.compileLateJoin(
            alloc,
            .{ .tables = &.{table} },
            &limits,
        );
        defer image.deinit();
        const owner = try p.run.context.admitLateJoin(
            alloc,
            image.bytes,
            image.expected,
            .{},
            &limits,
        );
        defer owner.deinit();
        const empty = Late.initial(owner.plan);
        var buf: [6]u8 = undefined;
        var scratch: [6]u8 = undefined;
        for (1..128) |code| {
            const word = buf[0..std.math.log2_int(usize, code)];
            for (word, 0..) |*letter, i| letter.* = "ab"[(code >> @intCast(i)) & 1];
            const expected = try append(empty, word);
            for (0..word.len + 1) |split| {
                const prefix = try append(empty, word[0..split]);
                const suffix = try append(empty, word[split..]);
                var both = try prefix.join(suffix, owner.index, &scratch);
                try equal(expected, both);
                try equal(oracle.scan(2, table, word).matches >= 2, try both.finish(0));
            }
        }
    }
}

const expanded = p.law.context.Late{ .tables = &.{ 59, 1, 17, 16, 5, 179 } };

test "§10.3 the raw graph overlaps the online candidate before discovering a finer join" {
    // Direct callers have the same overlap, even for one self-loop.
    const states = try alloc.alloc(p.data.State, 1);
    defer alloc.free(states);
    const edges = try alloc.alloc(p.data.Edge, 1);
    defer alloc.free(edges);
    states[0] = .{ .sort = 0, .view = 0 };
    edges[0] = .{ .output = 0, .target = 0 };
    const raw = p.data.Machine{ .states = states, .edges = edges, .action_count = 1 };
    for ([_]usize{ 28, 31 }) |limit| {
        var short = p.data.DerivationLimits{ .max_frontier_bytes = limit };
        var none = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try reject(
            error.Exhausted,
            p.quotient.minimizeFor(none.allocator(), raw, &short, .intermediate),
        );
        try std.testing.expect(!none.has_induced_failure);
    }
    var both = p.data.DerivationLimits{ .max_frontier_bytes = 32 };
    var reduced = try p.quotient.minimizeFor(alloc, raw, &both, .intermediate);
    defer reduced.deinit();
    try equal(32, reduced.frontier_bytes);
    var borrowed = try p.quotient.minimize(alloc, raw, .{ .max_frontier_bytes = 12 });
    defer borrowed.deinit();
    try equal(12, borrowed.frontier_bytes);

    const compile = p.compiler.context.compileLateJoin;
    // The fifth online class can never merge again. A fourth pass
    // would fail in this buffer and mask the known frontier exhaustion.
    var buffer: [272]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    for ([_]usize{ 272, 319 }) |limit| {
        var budget = p.data.DerivationLimits{ .max_frontier_bytes = limit };
        try reject(error.Exhausted, compile(fixed.allocator(), source, &budget));
        try equal(0, fixed.end_index);
    }
    // The fourth raw tuple needs a seven-slot product and five graph rows.
    for ([_]usize{ 266, 267 }) |limit| {
        var budget = p.data.DerivationLimits{ .max_frontier_bytes = limit };
        var fault = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 5 });
        const failure = if (limit < 267) error.Exhausted else error.OutOfMemory;
        try reject(failure, compile(fault.allocator(), source, &budget));
        try equal(limit == 267, fault.has_induced_failure);
    }
    var empty = p.data.DerivationLimits{ .max_work = 1 };
    var fault = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try reject(
        error.Exhausted,
        p.quotient.minimizeFor(fault.allocator(), raw, &empty, .intermediate),
    );
    try std.testing.expect(!fault.has_induced_failure);

    // 16 raw rows and 6 online rows, each with two letters and six selectors.
    const overlap = 22 * (@sizeOf(p.data.State) + 8 * @sizeOf(p.data.Edge));
    for ([_]usize{ 1518, overlap - 1 }) |limit| {
        var budget = p.data.DerivationLimits{ .max_frontier_bytes = limit };
        if (compile(alloc, expanded, &budget)) |value| {
            var image = value;
            defer image.deinit();
            return error.MissedGraphOverlap;
        } else |err| try equal(error.Exhausted, err);
        try equal(limit, budget.max_frontier_bytes);
    }
    var exact = p.data.DerivationLimits{ .max_frontier_bytes = overlap };
    var image = try compile(alloc, expanded, &exact);
    defer image.deinit();
    try equal(overlap, image.report.frontier_bytes);
    try equal(16, image.report.raw_states);
    try std.testing.expect(image.report.states > 6);
}

const ObserveWork = struct {
    budget: *const p.data.DerivationLimits,
    refused: ?usize = null,

    fn acquire(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *ObserveWork = @ptrCast(@alignCast(ctx));
        if (len == 5 * @sizeOf(u32) and self.budget.max_work == 0) {
            self.refused = len;
            return null;
        }
        return alloc.rawAlloc(len, alignment, ra);
    }

    fn release(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        alloc.rawFree(memory, alignment, ra);
    }
};

test "§10.3 exhausting the last work unit on action buckets leaves the map unallocated" {
    var budget = p.data.DerivationLimits{ .max_work = 3404 };
    var probe = ObserveWork{ .budget = &budget };
    const allocator = std.mem.Allocator{ .ptr = &probe, .vtable = &.{
        .alloc = ObserveWork.acquire,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = ObserveWork.release,
    } };
    try reject(error.Exhausted, p.compiler.context.compileLateJoin(allocator, expanded, &budget));
    try equal(0, budget.max_work);
    try equal(null, probe.refused);
}

test "§10.3 an incompatible minimum needs another open row beyond the terminal" {
    var storage: [640]u8 align(8) = undefined;
    for ([_]p.data.DerivationLimits{ .{ .max_states = 5 }, .{ .max_edges = 17 } }) |ceiling| {
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var limits = ceiling;
        try reject(
            error.Exhausted,
            p.compiler.context.compileLateJoin(fixed.allocator(), source, &limits),
        );
        try equal(0, fixed.end_index);
    }
    var exact = p.data.DerivationLimits{ .max_states = 6, .max_edges = 18 };
    var image = try p.compiler.context.compileLateJoin(alloc, source, &exact);
    defer image.deinit();
    try equal(6, image.report.states);
}

test "§10.3 admission checks the five-row join index before requesting decoded storage" {
    var limits = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLateJoin(alloc, source, &limits);
    defer image.deinit();
    const admit = p.run.context.admitLateJoin;
    const exact = p.data.DerivationLimits{
        .max_states = 5,
        .max_edges = 10,
        .max_work = 37,
        .max_frontier_bytes = 60,
    };
    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const fields = .{
        "max_states",
        "max_edges",
        "max_work",
        "max_frontier_bytes",
        "max_proof_bytes",
    };
    inline for (fields) |field| {
        var short = exact;
        @field(short, field) = if (comptime std.mem.eql(u8, field, "max_proof_bytes"))
            0
        else
            @field(short, field) - 1;
        try reject(
            error.Exhausted,
            admit(fail.allocator(), image.bytes, image.expected, .{}, &short),
        );
        try equal(false, fail.has_induced_failure);
    }
    var empty = p.data.DerivationLimits{ .max_work = 0 };
    try reject(error.Exhausted, admit(fail.allocator(), image.bytes, image.expected, .{}, &empty));
    try equal(false, fail.has_induced_failure);
    var funded = exact;
    try reject(
        error.LimitExceeded,
        admit(fail.allocator(), image.bytes, image.expected, .{ .max_states = 5 }, &funded),
    );
    try reject(
        error.OutOfMemory,
        admit(fail.allocator(), image.bytes, image.expected, .{}, &funded),
    );
    var at = exact;
    const joined = try admit(alloc, image.bytes, image.expected, .{}, &at);
    defer joined.deinit();
    try equal(0, at.max_work);
}

test "§10.3 refinement reserves whole blocks and only the emitted graph rows" {
    const compile = p.compiler.context.compileLateJoin;
    // Four online classes, five maps in blocks of 1 + 2 + 4 slots.
    // Both graphs include their own terminal. The probe map and
    // four buckets per byte remain live until emission finishes.
    const width = 4 * @sizeOf(u32);
    const stride = @sizeOf(p.data.State) + 3 * @sizeOf(p.data.Edge);
    const frontier = (5 + 6) * stride +
        7 * (width + 3 * @sizeOf(u32)) +
        width * (1 + 4 * @sizeOf(u32));
    var buffer: [640]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var short = p.data.DerivationLimits{ .max_frontier_bytes = frontier - 1 };
    try reject(error.Exhausted, compile(fixed.allocator(), source, &short));
    try equal(0, fixed.end_index);
    try equal(frontier - 1, short.max_frontier_bytes);
    var exact = p.data.DerivationLimits{ .max_frontier_bytes = frontier };
    var image = try compile(alloc, source, &exact);
    defer image.deinit();
    try equal(frontier, image.report.frontier_bytes);
    try equal(6, image.report.states);
}
