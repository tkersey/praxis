const std = @import("std");
const stream = @import("praxis").stream;
const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const reject = testing.expectError;
const S = stream.Stream(2, 2);

fn family(comptime symbols: usize) [1 << (2 * symbols)]stream.Stream(symbols, 2).Handler {
    var result: [1 << (2 * symbols)]stream.Stream(symbols, 2).Handler = undefined;
    for (&result, 0..) |*handler, mask| {
        for (handler, 0..) |*action, symbol| {
            for (action, 0..) |*output, seed| {
                output.* = @intCast(mask >> @intCast(2 * symbol + seed) & 1);
            }
        }
    }
    return result;
}

const handlers = family(2);
const identity = 10;
const parity = 6;
const complement = 5;
const separator: S.Query = .{ .first = identity, .second = parity, .after = 1, .seed = 0 };
const left = [_]u8{ 0, 0, 0, 1 };
const right = [_]u8{ 0, 1, 0, 0 };

const Consumer = struct {
    query: S.Query,
    calls: usize = 0,
    result: u8,

    fn call(self: *Consumer, bit: u8) void {
        const handler = if (self.calls < self.query.after) self.query.first else self.query.second;
        self.result = handlers[handler][bit][self.result];
        self.calls += 1;
    }
};

const Closure = struct {
    invoke: *const fn (*const Closure, *Consumer) ?*const Closure,
    captured: u8 = 0,
    previous: ?*const Closure = null,

    fn empty(_: *const Closure, _: *Consumer) ?*const Closure {
        return null;
    }

    fn send(self: *const Closure, consumer: *Consumer) ?*const Closure {
        consumer.call(self.captured);
        return self.previous;
    }

    fn push(self: *const Closure, bit: u8) Closure {
        return .{ .invoke = send, .previous = self, .captured = bit };
    }

    fn run(self: *const Closure, query: S.Query) u8 {
        var consumer = Consumer{ .query = query, .result = query.seed };
        var next: ?*const Closure = self;
        while (next) |closure| next = closure.invoke(closure, &consumer);
        return consumer.result;
    }
};

const Buffered = S.Window(4);
const Example = struct {
    closure: Closure,
    window: Buffered,

    fn push(self: *const Example, symbol: u8) !Example {
        var result = Example{ .closure = self.closure.push(symbol), .window = self.window };
        try result.window.push(symbol);
        return result;
    }

    fn key(self: *const Example) u64 {
        const w = &self.window;
        var recent: u64 = 1;
        for (0..w.ring.len) |i| recent = (recent << 1) | w.buffer[(w.ring.head + i) % w.buffer.len];
        const class: u64 = switch (w.ring.tail) {
            .whole => 0,
            .folded => |summary| summary.class,
        };
        return (class << 8) | recent;
    }

    fn compare(self: *const Example, table: ?*const S.Table, summary: S.Summary) !void {
        for (0..handlers.len) |h| {
            for (0..handlers.len) |g| {
                for (0..self.window.cap + 1) |after| {
                    for (0..2) |seed| {
                        const query = S.Query{
                            .first = @intCast(h),
                            .second = @intCast(g),
                            .after = after,
                            .seed = @intCast(seed),
                        };
                        const result = self.closure.run(query);
                        if (table) |code| try equal(result, try code.answer(summary, query));
                        try equal(result, try self.window.answer(query));
                    }
                }
            }
        }
    }
};

test "every reachable class and edge agrees with closures and the factored window" {
    var base = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer base.deinit();
    for ([_]usize{ 21, 43, 87, 175, 351 }, 0..) |expected, cap| {
        var table = try S.derive(testing.allocator, &handlers, cap, .newest_first, .{});
        defer table.deinit();
        try equal(expected, table.count());
        const Node = struct { example: Example, summary: S.Summary };
        const examples = try testing.allocator.alloc(Node, table.count());
        defer testing.allocator.free(examples);
        examples[0] = .{
            .summary = table.initial(),
            .example = .{
                .closure = .{ .invoke = Closure.empty },
                .window = try Buffered.init(&base, cap),
            },
        };
        var found: usize = 1;
        for (examples, 0..) |*node, i| {
            try expect(i < found);
            const example = &node.example;
            for (examples[0..i]) |*prior| try expect(prior.example.key() != example.key());
            try equal(i, node.summary.class);
            try example.compare(&table, node.summary);
            for ([_]u8{ 0, 1 }) |symbol| {
                const target = try table.push(node.summary, symbol);
                const candidate = try example.push(symbol);
                try candidate.compare(&table, target);
                if (target.class == found) {
                    examples[found] = .{ .example = candidate, .summary = target };
                    found += 1;
                }
                try expect(target.class < found);
                try equal(candidate.key(), examples[target.class].example.key());
                if (cap < 4) {
                    var extended = Example{
                        .closure = candidate.closure,
                        .window = example.window,
                    };
                    try extended.window.extend(symbol);
                    try extended.compare(null, target);
                }
            }
        }
        try equal(expected, found);
    }
}

fn summarize(table: *const S.Table, word: []const u8) !S.Summary {
    var summary = table.initial();
    for (word) |bit| summary = try table.push(summary, bit);
    return summary;
}

test "the handler family, direction and alphabet determine the residual" {
    const T = stream.Stream(3, 2);
    @setEvalBranchQuota(10000);
    const ternary = comptime family(3);
    var wider = try T.derive(testing.allocator, &ternary, 0, .newest_first, .{});
    defer wider.deinit();
    try equal(439, wider.count());
    var restricted = try S.derive(testing.allocator, &.{handlers[parity]}, 0, .newest_first, .{});
    defer restricted.deinit();
    try equal(2, restricted.count());
    var reversed = try S.derive(testing.allocator, &handlers, 0, .oldest_first, .{});
    defer reversed.deinit();
    try equal(21, reversed.count());
    try expect(!std.meta.eql(try summarize(&reversed, &left), try summarize(&reversed, &right)));
    const last: S.Query = .{ .first = 0, .second = 12, .after = 0, .seed = 0 };
    try equal(1, try reversed.answer(try summarize(&reversed, &left), last));
    try equal(0, try reversed.answer(try summarize(&reversed, &right), last));
}

test "migration cannot relabel old summaries but real new input buys new switch positions" {
    var base = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer base.deinit();
    var richer = try S.derive(testing.allocator, &handlers, 3, .newest_first, .{});
    defer richer.deinit();
    const common = try summarize(&base, &left);
    try equal(common, try summarize(&base, &right));
    try equal(4, common.class);
    try reject(error.InvalidQuery, base.answer(common, separator));
    try reject(error.IncompatibleSummary, richer.answer(common, separator));
    try reject(error.IncompatibleSummary, richer.push(common, 0));
    for ([_][4]u8{ left, right }, 0..) |word, index| {
        var window = try Buffered.init(&base, 0);
        for (word) |bit| try window.push(bit);
        var class = try summarize(&richer, &word);
        try equal(@as(u8, @intCast(index)), try richer.answer(class, separator));
        try reject(error.InvalidSymbol, window.extend(2));
        try reject(error.InvalidQuery, window.answer(separator));
        for ([_]u8{ 1, 0, 1 }) |symbol| {
            try window.extend(symbol);
            class = try richer.push(class, symbol);
        }
        for ([_]u8{ 1, 0, 1, 0, 0, 0, 1 }) |symbol| {
            for (0..4) |after| {
                var query = separator;
                query.after = after;
                try equal(try richer.answer(class, query), try window.answer(query));
            }
            try window.push(symbol);
            class = try richer.push(class, symbol);
        }
    }
}

test "a folded prefix cannot acquire switch positions by relabeling a window" {
    var base = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer base.deinit();
    var reference = try Buffered.init(&base, 1);
    try reference.push(1);
    try equal(0, try reference.answer(separator));
    for (0..4) |cap| {
        var w = try Buffered.init(&base, cap);
        for (0..cap + 1) |_| try w.push(1);
        const original = w;
        for (0..6) |changed| {
            if (changed == cap) continue;
            w.cap = changed;
            const invalid = w;
            try reject(error.IncompatibleSummary, w.answer(separator));
            try reject(error.IncompatibleSummary, w.push(0));
            try reject(error.IncompatibleSummary, w.extend(1));
            try equal(invalid, w);
        }
        w.cap = cap;
        try equal(original, w);
        try w.extend(0);
        var query = separator;
        query.after = cap + 1;
        try equal(1, try w.answer(query));
    }
    var early = try Buffered.init(&base, 3);
    try early.push(1);
    early.cap = 0;
    try reject(error.IncompatibleSummary, early.push(1));
    early.cap = 4;
    try equal(0, try early.answer(separator));
    const toggle = [_]S.Handler{handlers[parity]};
    var parity_table = try S.derive(testing.allocator, &toggle, 0, .newest_first, .{});
    defer parity_table.deinit();
    var folded = try Buffered.init(&parity_table, 0);
    try folded.push(1);
    try folded.push(1);
    try equal(parity_table.initial(), folded.ring.tail.folded);
    folded.cap = 1;
    try reject(error.IncompatibleSummary, folded.push(0));
}

test "retained summaries accept the same contract and reject equal-size changes" {
    const saved = blk: {
        var source = try S.derive(
            testing.allocator,
            &handlers,
            0,
            .newest_first,
            .{ .max_classes = 21 },
        );
        defer source.deinit();
        break :blk try summarize(&source, &right);
    };
    var copy = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer copy.deinit();
    const query = S.Query{ .first = identity, .second = parity, .after = 0, .seed = 0 };
    try equal(1, try copy.answer(saved, query));
    try equal(0, try copy.answer(try copy.push(saved, 1), query));
    var reordered = handlers;
    std.mem.swap(S.Handler, &reordered[identity], &reordered[parity]);
    var changed = try S.derive(testing.allocator, &reordered, 0, .newest_first, .{});
    defer changed.deinit();
    var reversed = try S.derive(testing.allocator, &handlers, 0, .oldest_first, .{});
    defer reversed.deinit();
    try equal(0, try changed.answer(try summarize(&changed, &right), query));
    for ([_]*const S.Table{ &changed, &reversed }) |other| {
        try equal(copy.count(), other.count());
        try reject(error.IncompatibleSummary, other.answer(saved, query));
        try reject(error.IncompatibleSummary, other.push(saved, 0));
        var empty = try Buffered.init(&copy, 0);
        empty.table = other;
        const unchanged = empty;
        try reject(error.IncompatibleSummary, empty.push(1));
        try reject(error.IncompatibleSummary, empty.extend(1));
        try reject(error.IncompatibleSummary, empty.answer(query));
        try equal(unchanged, empty);
        var window = try Buffered.init(&copy, 1);
        for (right) |bit| try window.push(bit);
        const before = window;
        window.table = other;
        try reject(error.IncompatibleSummary, window.answer(query));
        try reject(error.IncompatibleSummary, window.push(0));
        try reject(error.IncompatibleSummary, window.extend(0));
        window.table = &copy;
        try equal(before, window);
        try equal(1, try window.answer(query));
    }
}

test "checkpoint ownership spans stream specializations and reply phases" {
    const B = stream.Stream(2, 3);
    const toggle = B.Handler{ .{ 0, 1, 2 }, .{ 1, 0, 2 } };
    inline for (.{ stream.Stream(1, 1), stream.Stream(1, 3), S }) |Other| {
        const a = try Other.compile(
            testing.allocator,
            &.{@splat(@splat(0))},
            .{ .latest_switch = null },
            .{},
        );
        defer a.deinit();
        const b = try B.compile(testing.allocator, &.{toggle}, .{ .latest_switch = null }, .{});
        defer b.deinit();
        try b.push(1);
        try b.push(0);
        try b.seal(.{ .first = 0, .second = 0, .after = 0, .seed = 0 });
        try equal(.pending, try b.reply(1));
        for (0..3) |_| {
            const open = try a.checkpoint();
            const replying = try b.checkpoint();
            try reject(error.WrongCheckpoint, b.restore(open));
            try reject(error.WrongCheckpoint, a.restore(replying));
            try a.restore(open);
            try b.restore(replying);
            try reject(error.WrongCheckpoint, a.restore(open));
            try reject(error.WrongCheckpoint, b.restore(replying));
            try a.push(0);
        }
        try a.seal(.{ .first = 0, .second = 0, .after = 0, .seed = 0 });
        try equal(0, (try a.reply(3)).terminal);
        try equal(1, (try b.reply(1)).terminal);
        try reject(error.WrongPhase, b.reply(1));
    }
}

test "long compilation stays factored when enumeration exceeds the local work limit" {
    try reject(
        error.DerivationLimit,
        S.derive(testing.allocator, &handlers, 100, .newest_first, .{}),
    );
    var base = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer base.deinit();
    var window = try S.Window(100).init(&base, 100);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const session = try S.compile(arena.allocator(), &handlers, .{ .latest_switch = null }, .{});
    defer session.deinit();
    try equal(.persistent, session.representation());
    const factored = try S.compile(testing.allocator, &handlers, .{ .latest_switch = 100 }, .{});
    defer factored.deinit();
    try equal(.window, factored.representation());
    const alias = session;
    var result: u8 = 0;
    const length = 100_003;
    for (0..length) |i| {
        const bit: u8 = @intFromBool(i % 7 < 3);
        if (i < length - 100) result ^= bit;
        try window.push(bit);
        try session.push(bit);
        try factored.push(bit);
    }
    const query = S.Query{ .first = identity, .second = parity, .after = 100, .seed = 0 };
    try equal(result, try window.answer(query));
    try factored.seal(query);
    try equal(.pending, try factored.reply(99));
    const saved = try factored.checkpoint();
    try factored.restore(saved);
    try equal(result, (try factored.reply(1)).terminal);
    const before = try session.checkpoint();
    try reject(error.WrongPhase, alias.push(1));
    try reject(error.WrongPhase, alias.seal(query));
    try session.restore(before);
    try reject(error.WrongCheckpoint, alias.restore(before));
    try session.seal(query);
    try reject(error.WrongPhase, alias.push(0));
    try reject(error.WrongPhase, alias.seal(separator));
    try equal(.pending, try session.reply(0));
    try equal(.pending, try session.reply(99));
    const middle = try session.checkpoint();
    try reject(error.WrongCheckpoint, alias.restore(before));
    try reject(error.WrongPhase, session.reply(length));
    try session.restore(middle);
    try equal(.pending, try session.reply(length - 100));
    try equal(result, (try alias.reply(1)).terminal);
    try reject(error.WrongPhase, session.reply(0));
    try reject(error.WrongPhase, alias.checkpoint());
    try reject(error.WrongCheckpoint, alias.restore(middle));
}

test "counting calls changes the contract even for equal parity and a zero switch bound" {
    const private = [_]S.Handler{handlers[parity]};
    const fixed: S.Query = .{ .first = 0, .second = 0, .after = 0, .seed = 1 };
    for ([_]usize{ 0, 2, 2048 }) |length| {
        const compact = try S.compile(testing.allocator, &private, .{ .latest_switch = 0 }, .{});
        defer compact.deinit();
        const counted = try S.compile(testing.allocator, &private, .{
            .latest_switch = 0,
            .visibility = .terminal_and_work,
        }, .{});
        defer counted.deinit();
        try equal(.table, compact.representation());
        try equal(.persistent, counted.representation());
        for (0..length) |_| {
            try compact.push(1);
            try counted.push(1);
        }
        var invalid = fixed;
        invalid.after = 1;
        try reject(error.InvalidQuery, compact.seal(invalid));
        try reject(error.InvalidQuery, counted.seal(invalid));
        try compact.seal(fixed);
        try counted.seal(fixed);
        const ticket = try compact.checkpoint();
        const other = try counted.checkpoint();
        try reject(error.WrongCheckpoint, counted.restore(ticket));
        try counted.restore(other);
        try compact.restore(ticket);
        try equal(1, (try compact.reply(0)).terminal);
        const output = (try counted.reply(length)).terminal_and_work;
        try equal(1, output.result);
        try equal(length, output.calls);
        try reject(error.WrongPhase, compact.reply(length));
        try reject(error.WrongPhase, counted.reply(length));
    }
}

test "persistent execution preserves call order and promises no missing switch positions" {
    for ([_]stream.Order{ .newest_first, .oldest_first }, 0..) |order, result| {
        const session = try S.compile(testing.allocator, &handlers, .{
            .latest_switch = null,
            .order = order,
        }, .{});
        defer session.deinit();
        for (left) |bit| try session.push(bit);
        try session.seal(separator);
        try equal(@as(u8, @intCast(result)), (try session.reply(left.len)).terminal);
    }
}

fn trial(word: []const u8, second: u32, after: usize) !u8 {
    var bytes: [1024]u8 = undefined;
    var region = std.heap.FixedBufferAllocator.init(&bytes);
    const session = try S.compile(region.allocator(), &handlers, .{ .latest_switch = null }, .{});
    defer session.deinit();
    for (word) |symbol| try session.push(symbol);
    try session.seal(.{ .first = identity, .second = second, .after = after, .seed = 0 });
    return (try session.reply(word.len)).terminal;
}

test "independent single-use terminal selections recover every word through length twelve" {
    var storage: [12]u8 = undefined;
    for (0..storage.len + 1) |length| {
        const count = @as(usize, 1) << @intCast(length);
        for (0..count) |bits| {
            const word = storage[0..length];
            for (word, 0..) |*symbol, i| symbol.* = @intCast(bits >> @intCast(i) & 1);
            var j: usize = 0;
            while (try trial(word, complement, j) !=
                try trial(word, complement, j + 1)) : (j += 1)
            {
                try expect(j < length);
                const actual = try trial(word, parity, j) ^ try trial(word, parity, j + 1);
                try equal(word[length - 1 - j], actual);
            }
            try equal(length, j);
        }
    }
}

fn allocationTrial(allocator: std.mem.Allocator) !void {
    const window = try S.compile(allocator, &handlers, .{ .latest_switch = 100 }, .{});
    defer window.deinit();
    try equal(.window, window.representation());
    const session = try S.compile(allocator, &handlers, .{ .latest_switch = null }, .{});
    defer session.deinit();
    try session.push(1);
    try session.seal(separator);
    try equal(0, (try session.reply(1)).terminal);
}

test "admission, class and resource errors stay explicit" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationTrial, .{});
    try reject(error.DerivationLimit, S.compile(
        testing.allocator,
        &handlers,
        .{ .latest_switch = std.math.maxInt(usize) },
        .{},
    ));
    try reject(error.InvalidHandler, S.derive(testing.allocator, &.{}, 0, .newest_first, .{}));
    var invalid = handlers;
    invalid[7][1][0] = 2;
    try reject(error.InvalidHandler, S.derive(testing.allocator, &invalid, 0, .newest_first, .{}));
    const enormous = std.math.maxInt(usize);
    try reject(
        error.DerivationLimit,
        S.derive(testing.allocator, &handlers, enormous, .newest_first, .{}),
    );
    const small = stream.Limits{ .max_classes = 20 };
    try reject(
        error.DerivationLimit,
        S.derive(testing.allocator, &handlers, 0, .newest_first, small),
    );
    try reject(
        error.UnsupportedOrder,
        S.derive(testing.allocator, &handlers, 1, .oldest_first, .{}),
    );
    var table = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer table.deinit();
    try reject(error.InvalidSymbol, table.push(table.initial(), 2));
    var bad = table.initial();
    bad.class = 21;
    try reject(error.InvalidClass, table.push(bad, 1));
    try reject(error.InvalidClass, table.answer(bad, separator));
    var invalid_query = separator;
    invalid_query.after = 0;
    invalid_query.seed = 2;
    try reject(error.InvalidQuery, table.answer(table.initial(), invalid_query));
    var zero = try S.Window(0).init(&table, 0);
    try zero.push(1);
    try reject(error.CapacityExceeded, zero.extend(1));
}

const pair = [_]S.Handler{ handlers[identity], handlers[parity] };
const no_row = [_]stream.Limits{
    .{ .max_coordinates = 3 },
    .{ .max_work = 7 },
    .{ .max_classes = 0 },
};
const fits_pair = stream.Limits{
    .max_coordinates = 4,
    .max_work = 16,
    .max_classes = 2,
    .max_window_bytes = 1,
};

test "derivation rejects an impossible first row before allocating" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const alloc = failing.allocator();
    var invalid = pair;
    invalid[1][1][1] = 2;
    for (no_row) |limits| {
        try reject(error.InvalidHandler, S.derive(alloc, &invalid, 0, .newest_first, limits));
        try reject(error.UnsupportedOrder, S.derive(alloc, &pair, 1, .oldest_first, limits));
        try reject(error.DerivationLimit, S.derive(alloc, &pair, 0, .newest_first, limits));
    }
    try expect(!failing.has_induced_failure);
    var table = try S.derive(testing.allocator, &pair, 0, .newest_first, fits_pair);
    defer table.deinit();
    try equal(2, table.count());
}

test "finite compilation checks both representations before allocating" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const alloc = failing.allocator();
    const g = @import("praxis").language.Generator(2){
        .body = .{ .{ .consume = .{ 0, 1 } }, .previous },
    };
    const query = S.Query{ .first = 0, .second = 1, .after = 1, .seed = 0 };
    for (no_row) |limits| {
        for (0..2) |cap| {
            try reject(
                error.InvalidHandler,
                S.compile(alloc, &.{}, .{ .latest_switch = cap }, limits),
            );
            try reject(
                error.DerivationLimit,
                S.compile(alloc, &pair, .{ .latest_switch = cap }, limits),
            );
        }
        const session = try S.lower(testing.allocator, g, &pair, .{ .latest_switch = 1 }, limits);
        defer session.deinit();
        try equal(.persistent, session.representation());
        try session.push(1);
        try session.seal(query);
        try equal(0, (try session.reply(1)).terminal);
    }
    try reject(error.DerivationLimit, S.compile(alloc, &pair, .{ .latest_switch = 2 }, fits_pair));
    try expect(!failing.has_induced_failure);
    try reject(error.OutOfMemory, S.compile(alloc, &pair, .{ .latest_switch = 1 }, fits_pair));
    const window = try S.compile(testing.allocator, &pair, .{ .latest_switch = 1 }, fits_pair);
    defer window.deinit();
    try equal(.window, window.representation());
    try window.push(1);
    try window.seal(query);
    try equal(0, (try window.reply(1)).terminal);
}

fn expectPersistentLimit(cap: usize, limits: stream.Limits) !void {
    const Unit = stream.Stream(1, 1);
    const one = [_]Unit.Handler{.{.{0}}};
    var storage: [4096]u8 = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = region.allocator();
    try reject(error.DerivationLimit, Unit.compile(alloc, &one, .{ .latest_switch = cap }, limits));
    const session = try Unit.lower(
        alloc,
        .{ .body = .{ .{ .consume = .{0} }, .previous } },
        &one,
        .{ .latest_switch = cap },
        limits,
    );
    defer session.deinit();
    try equal(.persistent, session.representation());
    try session.push(0);
    try session.seal(.{ .first = 0, .second = 0, .after = cap, .seed = 0 });
    try equal(.pending, try session.reply(0));
    try equal(0, (try session.reply(1)).terminal);
}

test "a window cannot occupy the entire address space" {
    const max = std.math.maxInt(usize);
    try expectPersistentLimit(max, .{ .max_window_bytes = max });
}

test "a coordinate row and its scratch space must fit together" {
    const max = std.math.maxInt(usize);
    for ([_]usize{ max - 1, max / 2 }) |cap| {
        try expectPersistentLimit(cap, .{ .max_coordinates = max, .max_work = max });
    }
}

const SealOnAllocation = struct {
    session: ?*S.Session = null,
    result: ?(stream.Error!void) = null,
    fail: bool,

    const query: S.Query = .{ .first = identity, .second = parity, .after = 0, .seed = 0 };

    fn allocator(self: *SealOnAllocation) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = acquire,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn acquire(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *SealOnAllocation = @ptrCast(@alignCast(ctx));
        if (self.session) |session| {
            self.session = null;
            self.result = session.seal(query);
            if (self.fail) return null;
        }
        return testing.allocator.rawAlloc(len, alignment, ra);
    }

    fn release(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(bytes, alignment, ra);
    }
};

test "a persistent push excludes reentrant sealing even when allocation fails" {
    const generator = @import("praxis").language.Generator(2){
        .body = .{ .{ .consume = .{ 0, 1 } }, .previous },
    };
    for ([_]bool{ false, true }) |fail| {
        var probe = SealOnAllocation{ .fail = fail };
        const session = try S.lower(
            probe.allocator(),
            generator,
            &handlers,
            .{ .latest_switch = 0 },
            .{ .max_classes = 0 },
        );
        defer session.deinit();
        try equal(.persistent, session.representation());
        probe.session = session;
        if (fail) try reject(error.OutOfMemory, session.push(1)) else try session.push(1);
        try reject(error.WrongPhase, probe.result orelse return error.MissingCallback);
        if (fail) try session.push(1);
        try session.seal(SealOnAllocation.query);
        try equal(.pending, try session.reply(0));
        try equal(1, (try session.reply(1)).terminal);
        try reject(error.WrongPhase, session.reply(1));
    }
}

test "a failed push leaves accepted calls and the one terminal right intact" {
    var local = handlers;
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const session = try S.compile(failing.allocator(), &local, .{
        .latest_switch = null,
        .visibility = .terminal_and_work,
    }, .{});
    defer session.deinit();
    local[parity] = handlers[identity];
    try session.push(1);
    failing.fail_index = failing.alloc_index;
    try reject(error.OutOfMemory, session.push(1));
    try reject(error.InvalidSymbol, session.push(2));
    try session.seal(.{ .first = identity, .second = parity, .after = 0, .seed = 0 });
    const output = (try session.reply(1)).terminal_and_work;
    try equal(1, output.calls);
    try equal(1, output.result);
    try reject(error.WrongPhase, session.reply(1));
}

test "a three-state consumer can observe residues beyond Boolean parity" {
    const Mod = stream.Stream(1, 3);
    const increment = Mod.Handler{.{ 1, 2, 0 }};
    var table = try Mod.derive(testing.allocator, &.{increment}, 0, .newest_first, .{});
    defer table.deinit();
    try equal(3, table.count());
    var class = table.initial();
    for (0..12) |n| {
        const query = Mod.Query{ .first = 0, .second = 0, .after = 0, .seed = 2 };
        try equal(@as(u8, @intCast((n + 2) % 3)), try table.answer(class, query));
        class = try table.push(class, 0);
    }
}

test "source call order and projection survive an exhausted specialization" {
    const G = @import("praxis").language.Generator(2);
    const flipped = G.Call{ .consume = .{ 1, 0 } };
    const word = [_]u8{ 0, 0, 1 };
    const alloc = testing.allocator;
    const unbounded = S.Observer{ .latest_switch = null };
    try reject(
        error.InvalidGenerator,
        S.lower(alloc, .{ .body = .{ .previous, .previous } }, &handlers, unbounded, .{}),
    );
    try reject(
        error.InvalidGenerator,
        S.lower(alloc, .{ .body = .{ flipped, flipped } }, &handlers, unbounded, .{}),
    );
    const generators = [_]G{
        .{ .body = .{ flipped, .previous } },
        .{ .body = .{ .previous, flipped } },
    };
    for (generators, 0..) |g, index| {
        for ([_]u32{ 0, 8192 }) |limit| {
            const session = try S.lower(
                alloc,
                g,
                &handlers,
                .{ .latest_switch = 1 },
                .{ .max_classes = limit },
            );
            defer session.deinit();
            if (limit == 0) try equal(.persistent, session.representation()) else if (index == 1)
                try equal(.window, session.representation());
            for (word) |symbol| try session.push(symbol);
            var outside = separator;
            outside.after = 2;
            try reject(error.InvalidQuery, session.seal(outside));
            try session.seal(separator);
            const ticket = try session.checkpoint();
            try session.restore(ticket);
            var result = try session.reply(1);
            while (result == .pending) result = try session.reply(1);
            try equal(@as(u8, @intCast(index)), result.terminal);
            try reject(error.WrongPhase, session.reply(1));
        }
    }
}

test "a failed table and its window fallback share a transition budget" {
    const g = @import("praxis").language.Generator(2){
        .body = .{ .{ .consume = .{ 0, 1 } }, .previous },
    };
    for (1300..2400) |work| {
        const s = try S.lower(
            testing.allocator,
            g,
            &handlers,
            .{ .latest_switch = 1 },
            .{ .max_work = work },
        );
        defer s.deinit();
        const first_cost: usize = if (work < 2048) 0 else 1024;
        const expected: S.Representation = if (work - first_cost < 1344) .persistent else .window;
        try equal(expected, s.representation());
    }
}

test "retained input binds the window even when its transformation is the identity" {
    var base = try S.derive(testing.allocator, &pair, 0, .newest_first, .{});
    defer base.deinit();
    const word = [_]u8{ 1, 1 };
    const query = S.Query{ .first = 0, .second = 1, .after = 1, .seed = 0 };
    for (1..word.len + 1) |len| {
        const saved = try summarize(&base, word[0..len]);
        if (len == 2) try equal(base.initial(), saved);
        var window = try Buffered.init(&base, 0);
        window.ring.tail = .{ .folded = saved };
        window.cap = 1;
        const invalid = window;
        try reject(error.IncompatibleSummary, window.answer(query));
        try reject(error.IncompatibleSummary, window.push(0));
        try reject(error.IncompatibleSummary, window.extend(1));
        try equal(invalid, window);
        window.cap = 0;
        try window.extend(1);
        try equal(@as(u8, @intCast(len % 2)), try window.answer(query));
    }
}

test "a matching summary cannot rebind a window to an unsupported table" {
    var base = try S.derive(testing.allocator, &handlers, 0, .newest_first, .{});
    defer base.deinit();
    var reversed = try S.derive(testing.allocator, &handlers, 0, .oldest_first, .{});
    defer reversed.deinit();
    var richer = try S.derive(testing.allocator, &handlers, 1, .newest_first, .{});
    defer richer.deinit();
    for ([_]*const S.Table{ &reversed, &richer }) |other| {
        var w = try Buffered.init(&base, 1);
        w.table = other;
        w.ring.tail = .{ .whole = other.origin };
        const invalid = w;
        try reject(error.IncompatibleSummary, w.push(0));
        try reject(error.IncompatibleSummary, w.extend(1));
        try reject(error.IncompatibleSummary, w.answer(separator));
        try equal(invalid, w);
    }
}

test "oldest-first finite sessions check limits before allocation" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const contract = stream.Contract{ .latest_switch = 1, .order = .oldest_first };
    for (no_row ++ [_]stream.Limits{.{ .max_window_bytes = 0 }}) |limits| {
        try reject(error.DerivationLimit, S.compile(failing.allocator(), &pair, contract, limits));
    }
    try expect(!failing.has_induced_failure);
    try reject(error.OutOfMemory, S.compile(failing.allocator(), &pair, contract, fits_pair));
}

test "oldest-first finite sessions keep the calls before the switch in order" {
    const word = [_]u8{ 0, 1, 0, 0, 1, 1, 0 };
    for (1..4) |cap| {
        for (0..word.len + 1) |len| {
            for (0..cap + 1) |after| {
                for ([_]u32{ identity, 12, parity }, [_]u32{ 12, identity, 9 }) |first, second| {
                    var failing = testing.FailingAllocator.init(testing.allocator, .{});
                    const session = try S.compile(failing.allocator(), &handlers, .{
                        .latest_switch = cap,
                        .order = .oldest_first,
                    }, .{ .max_window_bytes = cap, .max_classes = 21, .max_work = 1344 });
                    defer session.deinit();
                    try equal(.window, session.representation());
                    failing.fail_index = failing.alloc_index;
                    const query = S.Query{
                        .first = first,
                        .second = second,
                        .after = after,
                        .seed = 1,
                    };
                    var direct = Consumer{ .query = query, .result = query.seed };
                    for (word[0..len]) |bit| {
                        direct.call(bit);
                        try session.push(bit);
                    }
                    try session.seal(query);
                    const calls = @min(cap, len);
                    if (calls > 0) try equal(.pending, try session.reply(calls - 1));
                    const ticket = try session.checkpoint();
                    try session.restore(ticket);
                    try equal(direct.result, (try session.reply(@min(calls, 1))).terminal);
                    try reject(error.WrongPhase, session.reply(1));
                    try expect(!failing.has_induced_failure);
                }
            }
        }
    }
}

test "fixed buffer reuse after persistent sessions in either call order" {
    const query = S.Query{ .first = 0, .second = 1, .after = 1, .seed = 0 };
    var bytes: [1024]u8 align(16) = undefined;
    for ([_]stream.Order{ .oldest_first, .newest_first }) |order| {
        var region = std.heap.FixedBufferAllocator.init(&bytes);
        for ([_]usize{ 40, 40, 0, 1, 39, 40 }, 0..) |length, i| {
            const session = try S.compile(
                region.allocator(),
                &pair,
                .{ .latest_switch = null, .order = order },
                .{},
            );
            for (0..length) |j| try session.push(@intFromBool(j == 0));
            switch (i % 3) {
                0 => {},
                1 => {
                    try session.seal(query);
                    try equal(.pending, try session.reply(1));
                    _ = try session.checkpoint();
                },
                else => {
                    try session.seal(query);
                    const expected: u8 = @intFromBool(order == .newest_first and length > 1);
                    try equal(expected, (try session.reply(length)).terminal);
                },
            }
            session.deinit();
            try equal(0, region.end_index);
        }
    }
}

test "persistent handler alignment preserves a live prefix across retries" {
    var bytes: [1024]u8 align(16) = undefined;
    for ([_]stream.Order{ .oldest_first, .newest_first }) |order| {
        for (0..8) |prefix| {
            var region = std.heap.FixedBufferAllocator.init(&bytes);
            const keep = try region.allocator().alloc(u8, prefix);
            @memset(keep, 0xa5);
            for (0..200) |i| {
                const session = try S.compile(
                    region.allocator(),
                    pair[0..1],
                    .{ .latest_switch = null, .order = order },
                    .{},
                );
                if (i == 0) {
                    while (session.push(0)) {} else |err| try equal(error.OutOfMemory, err);
                    try session.seal(.{ .first = 0, .second = 0, .after = 0, .seed = 1 });
                    try equal(1, (try session.reply(bytes.len)).terminal);
                }
                session.deinit();
                try equal(prefix, region.end_index);
                for (keep) |byte| try equal(0xa5, byte);
            }
        }
    }
}

test "fixed workspace supports repeated table construction and fallback" {
    const g = @import("praxis").language.Generator(2){
        .body = .{ .{ .consume = .{ 0, 1 } }, .previous },
    };
    var storage: [16384]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = region.allocator();
    const prefix = try alloc.alloc(u8, 1);
    defer alloc.free(prefix);
    for (0..3) |_| {
        var table = try S.derive(alloc, &pair, 1, .newest_first, .{});
        _ = try table.push(table.initial(), 1);
        table.deinit();
        try equal(prefix.len, region.end_index);
        for ([_]stream.Limits{ .{}, .{ .max_classes = 1 } }) |limits| {
            const session = try S.lower(alloc, g, &pair, .{ .latest_switch = 1 }, limits);
            const expected: S.Representation = if (limits.max_classes == 1) .persistent else .table;
            try equal(expected, session.representation());
            try session.push(0);
            session.deinit();
            try equal(prefix.len, region.end_index);
        }
    }
}

test "byte-wide stream cycle covers every transition at the exact work limit" {
    const Wide = stream.Stream(256, 256);
    var source: [1]Wide.Handler = undefined;
    for (&source[0], 0..) |*row, symbol| {
        for (row, 0..) |*entry, seed| entry.* = @truncate(seed + symbol + 1);
    }
    const work = 256 * 256 * 256;
    try reject(
        error.DerivationLimit,
        Wide.derive(testing.allocator, &source, 0, .newest_first, .{ .max_work = work - 1 }),
    );
    var table = try Wide.derive(
        testing.allocator,
        &source,
        0,
        .newest_first,
        .{ .max_work = work },
    );
    defer table.deinit();
    try equal(256, table.count());
    var summary = table.initial();
    for (0..256) |offset| {
        for (0..256) |symbol| {
            const next = try table.push(summary, @intCast(symbol));
            const seed: u8 = @truncate(offset * 19 + symbol * 23);
            const expected: u8 = @truncate(seed + offset + symbol + 1);
            const query = Wide.Query{ .first = 0, .second = 0, .after = 0, .seed = seed };
            try equal(expected, try table.answer(next, query));
        }
        summary = try table.push(summary, 0);
    }
    try equal(table.initial().class, summary.class);
}
