const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle").late;
const Late = p.run.context.Late;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const letters = [_][]const u8{ "b", "a" };

fn append(start: Late, word: []const u8) !Late {
    var result = start;
    for (word) |letter| try result.push(if (letter == 'a') .a else .b);
    return result;
}

fn compile(tables: []const u8) !*const p.run.context.LatePlan {
    var budget: p.data.DerivationLimits = .{};
    var image = try p.compiler.context.compileLate(alloc, .{ .tables = tables }, &budget);
    defer image.deinit();
    return p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
}

const Word = struct {
    bytes: [17]u8 = undefined,
    len: usize = 0,
};
const open_count = 2927;
const Words = [open_count]Word;

fn class(state: Late) !u32 {
    var buf: [p.run.cut_size]u8 = undefined;
    const image = try p.check.CutImage.parse(try state.freeze(&buf));
    if (image.phase != 0 or image.class >= open_count) return error.UnexpectedClass;
    return image.class;
}

fn enumerate(empty: Late, words: *Words) !void {
    var seen: [open_count]bool = @splat(false);
    seen[try class(empty)] = true;
    words[0] = .{};
    var count: usize = 1;
    for (words, 0..) |*entry, i| {
        if (i == count) return error.UnreachableClass;
        const state = try append(empty, entry.bytes[0..entry.len]);
        for (letters) |letter| {
            const next = try class(try append(state, letter));
            if (seen[next]) continue;
            if (entry.len == entry.bytes.len) return error.LongRepresentative;
            seen[next] = true;
            words[count] = entry.*;
            words[count].bytes[entry.len] = letter[0];
            words[count].len += 1;
            count += 1;
        }
    }
}

test "§7.3 both prepend maps commute with pushes and ordered regrouping preserves each selector" {
    var tables: [256]u8 = undefined;
    for (&tables, 0..) |*table, i| table.* = @intCast(i);
    const plan = try compile(&tables);
    defer plan.deinit();
    try expectNoStorage(plan, 0);
    var budget: p.data.DerivationLimits = .{};
    const index = try plan.prepareJoin(alloc, &budget);
    defer index.deinit();
    const empty = Late.initial(plan);
    const words = try alloc.create(Words);
    defer alloc.destroy(words);
    try enumerate(empty, words);
    var buf: [17]u8 = undefined;
    var longest: usize = 0;
    var total: u64 = 0;
    for (words) |*entry| {
        const word = entry.bytes[0..entry.len];
        errdefer std.debug.print("prefix '{s}'\n", .{word});
        longest = @max(longest, word.len);
        total += word.len;
        const state = try append(empty, word);
        try equal(state, try empty.join(state, index, &buf));
        try equal(state, try state.join(empty, index, &buf));
        for (letters) |x| {
            const left = try append(empty, x);
            const xs = try left.join(state, index, &buf);
            try equal(try append(left, word), xs);
            try equal(try append(state, x), try state.join(left, index, &buf));
            for (letters) |y| {
                const right = try append(empty, y);
                const sy = try append(state, y);
                const xsy = try left.join(sy, index, &buf);
                try equal(try append(xs, y), xsy);
                try equal(xsy, try xs.join(right, index, &buf));
            }
        }
        const first = try append(empty, word[0 .. word.len / 3]);
        const middle = try append(empty, word[word.len / 3 .. 2 * word.len / 3]);
        const last = try append(empty, word[2 * word.len / 3 ..]);
        const first_two = try first.join(middle, index, &buf);
        const last_two = try middle.join(last, index, &buf);
        const joined = try first_two.join(last, index, &buf);
        try equal(state, joined);
        try equal(joined, try first.join(last_two, index, &buf));
        for (tables) |table| {
            var trial = joined;
            try equal(oracle.scan(2, table, word).matches >= 2, try trial.finish(table));
        }
    }
    try equal(17, longest);
    try equal(30982, total);
    try equal(longest, index.maxLength());
    try equal(total, index.totalLength());

    const a = try append(empty, "a");
    const b = try append(empty, "b");
    var abb = try append(try a.join(b, index, &buf), "b");
    var bab = try append(try b.join(a, index, &buf), "b");
    try equal(true, try abb.finish(193));
    try equal(false, try bab.finish(193));
}

test "§§7.3, 13.2 table 59 loses the distinction needed for prepend but remains usable online" {
    const plan = try compile(&.{59});
    defer plan.deinit();
    const empty = Late.initial(plan);
    const a = try append(empty, "a");
    const b = try append(empty, "b");
    try equal(a, b);
    var budget: p.data.DerivationLimits = .{};
    try std.testing.expectError(error.JoinUnsupported, plan.prepareJoin(alloc, &budget));
    var ba = try append(b, "a");
    var bb = try append(b, "b");
    try equal(true, try ba.finish(0));
    try equal(false, try bb.finish(0));
}

const reject = std.testing.expectError;
const Limits = p.data.DerivationLimits;

test "§7.3 each of the two prepend equations can fail alone" {
    for (
        [_]u8{ 3, 18 },
        [_][]const u8{ "a", "b" },
        [_][]const u8{ "b", "ba" },
        [_][]const u8{ "a", "a" },
    ) |id, x, v, y| {
        const plan = try compile(&.{id});
        defer plan.deinit();
        const empty = Late.initial(plan);
        try equal(empty, try append(empty, v));
        const prefix = try append(empty, x);
        var first = try append(prefix, y);
        var second = try append(try append(prefix, v), y);
        try std.testing.expect(try first.finish(0) != try second.finish(0));
        var budget = Limits{};
        try reject(error.JoinUnsupported, plan.prepareJoin(alloc, &budget));
    }
}

fn pure(ids: []const u8) !*const p.run.context.LatePlan {
    var budget = Limits{};
    var image = try p.compiler.context.compileLate(
        alloc,
        .{ .controls = 1, .tables = ids },
        &budget,
    );
    defer image.deinit();
    return p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
}

test "§7.3 independently admitted copies compose, crossed plans and completed chunks refuse" {
    const first = try pure(&.{ 1, 2 });
    defer first.deinit();
    const second = try pure(&.{ 1, 2 });
    defer second.deinit();
    const crossed = try pure(&.{ 2, 1 });
    defer crossed.deinit();
    var limits = Limits{};
    const index = blk: {
        const source = try pure(&.{ 1, 2 });
        defer source.deinit();
        break :blk try source.prepareJoin(alloc, &limits);
    };
    defer index.deinit();
    const left = try append(Late.initial(first), "a");
    const right = try append(Late.initial(second), "bba");
    const other = try append(Late.initial(crossed), "a");
    const wrong = try crossed.prepareJoin(alloc, &limits);
    defer wrong.deinit();
    var buf: [3]u8 = undefined;
    try reject(error.WrongPlan, left.join(right, wrong, &buf));
    try reject(error.WrongPlan, other.join(right, index, &buf));
    try reject(error.WrongPlan, left.join(other, index, &buf));
    try reject(error.InsufficientScratch, left.join(right, index, buf[0..2]));
    var malformed = left;
    malformed.cut.class = 10;
    try reject(error.InvalidClass, malformed.join(right, index, &buf));
    malformed = left;
    malformed.cut.identity.digest[0] ^= 1;
    try reject(error.WrongPlan, left.join(malformed, index, &buf));
    var finished = left;
    _ = try finished.finish(0);
    try reject(error.Finished, finished.join(right, index, &buf));
    try reject(error.Finished, right.join(finished, index, &buf));
    try equal(left, try left.join(Late.initial(second), index, &.{}));
    try equal(try append(left, "bba"), try left.join(right, index, &buf));
}

fn prepare(a: std.mem.Allocator, plan: *const p.run.context.LatePlan) !void {
    var limits = Limits{};
    const index = try plan.prepareJoin(a, &limits);
    defer index.deinit();
    try equal(4, index.maxLength());
}

fn expectNoStorage(plan: *const p.run.context.LatePlan, work: u64) !void {
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var limits = Limits{ .max_work = work };
    try reject(error.Exhausted, plan.prepareJoin(failing.allocator(), &limits));
    try std.testing.expect(!failing.has_induced_failure);
}

test "§10.3 index allocation, expiration and exact work limits leave the input usable" {
    const plan = try pure(&.{ 1, 2 });
    defer plan.deinit();
    const state = try append(Late.initial(plan), "a");
    // Nine parent entries and two initial transitions precede the traversal.
    for (0..9 + 2) |work| try expectNoStorage(plan, work);
    try std.testing.checkAllAllocationFailures(alloc, prepare, .{plan});
    var memory: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(memory[1..]);
    var limits = Limits{};
    const measured = try plan.prepareJoin(fixed.allocator(), &limits);
    const retained = fixed.end_index;
    measured.deinit();
    try equal(0, fixed.end_index);
    var stopped = std.atomic.Value(bool).init(true);
    var cancelled = Limits{ .expired = &stopped };
    try reject(error.Exhausted, plan.prepareJoin(alloc, &cancelled));
    var exact = Limits{
        .max_states = 9,
        .max_edges = 18,
        .max_proof_bytes = retained,
        .max_frontier_bytes = 108,
        .max_work = 65,
    };
    const fields = .{
        "max_states",
        "max_edges",
        "max_frontier_bytes",
        "max_work",
        "max_proof_bytes",
    };
    inline for (fields) |field| {
        var short = exact;
        @field(short, field) -= 1;
        try reject(error.Exhausted, plan.prepareJoin(alloc, &short));
    }
    const index = try plan.prepareJoin(alloc, &exact);
    defer index.deinit();
    try equal(0, exact.max_work);
    var buf: [1]u8 = undefined;
    var both = try state.join(state, index, &buf);
    try equal(true, try both.finish(0));
}

fn admit(machine: p.data.Machine) !*const p.run.context.LatePlan {
    const binding: [32]u8 = @splat(9);
    const bytes = try p.check.encode(alloc, machine, binding);
    defer alloc.free(bytes);
    return p.run.context.admitLate(alloc, bytes, try p.check.identity(machine, binding), .{});
}

test "§7.3 reject unreachable classes and a different graph with the same binding" {
    const end = p.data.Edge{ .target = 2, .output = 3 };
    const stay = p.data.Edge{ .target = 0, .output = 0 };
    const next = p.data.Edge{ .target = 1, .output = 0 };
    var rows = [_]p.data.Edge{
        next,
        stay,
        .{ .target = 2, .output = 1 },
        next,
        next,
        .{ .target = 2, .output = 2 },
        end,
        end,
        end,
    };
    const machine = p.data.Machine{
        .states = &.{
            .{ .sort = 0, .view = 0 },
            .{ .sort = 0, .view = 0 },
            .{ .sort = 1, .view = 0 },
        },
        .action_count = 3,
        .edges = &rows,
    };
    const plan = try admit(machine);
    defer plan.deinit();
    var budget = Limits{};
    const index = try plan.prepareJoin(alloc, &budget);
    defer index.deinit();
    rows[0] = stay;
    const other = try admit(machine);
    defer other.deinit();
    try reject(error.JoinUnsupported, other.prepareJoin(alloc, &budget));
    try reject(error.WrongPlan, Late.initial(plan).join(Late.initial(other), index, &.{}));
}
