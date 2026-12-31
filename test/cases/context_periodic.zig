const std = @import("std");
const p = @import("praxis");
const periodic = @import("oracle").periodic;
const joint = @import("oracle").joint;
const choice = @import("oracle").pending;
const c = p.data.context.periodic;
const compiler = p.compiler.context;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const Limits = p.data.DerivationLimits;

const blocks = [_]c.Site{ .{ .width = 4 }, .{ .width = 4 }, .{ .width = 4 }, .{ .width = 0 } };

fn compile(source: c.Source) !c.Machine {
    var limits = Limits{};
    return compiler.compilePeriodic(alloc, source, &limits);
}

fn distinct(values: []const u32) !usize {
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(alloc);
    for (values) |id| try seen.put(alloc, id, {});
    return seen.count();
}

fn sameKernel(comptime T: type, observed: []const T, ids: []const u32) !void {
    try equal(observed.len, ids.len);
    var f: std.AutoHashMapUnmanaged(T, u32) = .empty;
    defer f.deinit(alloc);
    var g: std.AutoHashMapUnmanaged(u32, T) = .empty;
    defer g.deinit(alloc);
    for (observed, ids) |key, id| {
        const a = try f.getOrPut(alloc, key);
        if (!a.found_existing) a.value_ptr.* = id;
        try equal(a.value_ptr.*, id);
        const b = try g.getOrPut(alloc, id);
        if (!b.found_existing) b.value_ptr.* = key;
        try equal(b.value_ptr.*, key);
    }
}

fn answer(m: c.Machine, id: u32, script: []const c.Step) !u8 {
    var run = p.run.context.Periodic{ .cells = m.cells, .state = id };
    for (script[0 .. script.len - 1]) |step| try equal(null, try run.step(step));
    return (try run.step(script[script.len - 1])).?;
}

fn replaySeparators(m: c.Machine) !void {
    var scratch: [128]c.Step = undefined;
    var budget = Limits{};
    for (m.cells, 0..) |left, i| {
        for (m.cells[0..i], 0..) |right, j| {
            if (!std.meta.eql(left.sort, right.sort)) continue;
            const a: u32 = @intCast(i);
            const b: u32 = @intCast(j);
            const w = (try compiler.distinguishPeriodic(m.cells, a, b, &scratch, &budget)).?;
            try expect(try answer(m, a, w) != try answer(m, b, w));
            const short = scratch[0 .. w.len - 1];
            try fails(error.Exhausted, compiler.distinguishPeriodic(m.cells, a, b, short, &budget));
        }
    }
}

test "§9.6 all reachable distinctions have legal clients at their sort" {
    const observations = try alloc.alloc([4]u16, 4096);
    defer alloc.free(observations);
    for ([_]usize{ 8, 15, 26 }, [_]usize{ 16, 31, 57 }, [_]usize{ 30, 146, 465 }, 0..) |
        initial,
        phase,
        total,
        h,
    | {
        var m = try compile(.{ .sites = &blocks, .initial = @intCast(h) });
        defer m.deinit(alloc);
        try equal(total, m.cells.len);
        try equal(initial, try distinct(m.entries));
        var count: usize = 0;
        const sort = m.cells[m.entries[0]].sort;
        for (m.cells) |cell| {
            if (std.meta.eql(sort, cell.sort)) count += 1;
        }
        try equal(phase, count);
        for (observations, 0..) |*v, raw| v.* = joint.observe(4, @intCast(raw), @intCast(h));
        try sameKernel([4]u16, observations, m.entries);
        try replaySeparators(m);
    }
}

fn checkClients(m: c.Machine, clients: periodic.Clients) !void {
    const Answers = periodic.Clients.Answers;
    const observations = try alloc.alloc(Answers, 4096);
    defer alloc.free(observations);
    for (observations, 0..) |*v, raw| v.* = clients.observe(@intCast(raw));
    try sameKernel(Answers, observations, m.entries);
}

test "§9.6 site permissions and private return operations change the kernel" {
    for ([_]usize{ 8, 12, 10, 14, 9, 13, 11, 15 }, 0..) |count, mask| {
        var sites = blocks;
        for (sites[1..], 0..) |*s, j| s.down = (mask >> @intCast(j)) & 1 != 0;
        var m = try compile(.{ .sites = &sites, .initial = 1 });
        defer m.deinit(alloc);
        try equal(count, try distinct(m.entries));
        try checkClients(m, .{ .down = @intCast(mask) });
    }
    const variants = [_][2]c.Op{ .{ .keep, .reset }, .{ .up, .reset }, .{ .pred, .up } };
    const words = [_][2]periodic.Action{ .{ .stay, .clear }, .{ .inc, .clear }, .{ .dec, .inc } };
    for (variants, words, [_]usize{ 8, 64, 263 }) |ops, actions, count| {
        var m = try compile(.{ .sites = &blocks, .initial = 1, .cleanup = ops });
        defer m.deinit(alloc);
        try equal(count, try distinct(m.entries));
        try checkClients(m, .{ .actions = actions });
    }
    var thirds = try compile(.{ .sites = &blocks, .initial = 1, .read = &.{ 0, 1, 2 } });
    defer thirds.deinit(alloc);
    try equal(40, try distinct(thirds.entries));
    try checkClients(thirds, .{ .modulus = 3 });
}

test "§9.6 equal size does not establish translation in either direction" {
    var a = try compile(.{ .sites = &blocks, .initial = 0 });
    defer a.deinit(alloc);
    var r = try compile(.{ .sites = &blocks, .initial = 0, .cleanup = .{ .keep, .reset } });
    defer r.deinit(alloc);
    try equal(8, try distinct(a.entries));
    try equal(8, try distinct(r.entries));
    try checkClients(a, .{ .down = 0 });
    try checkClients(r, .{ .down = 0, .actions = .{ .stay, .clear } });
    try equal(a.entries[0], a.entries[3]);
    try expect(r.entries[0] != r.entries[3]);
    try equal(r.entries[1], r.entries[3]);
    try expect(a.entries[1] != a.entries[3]);
    const word = &[_]c.Step{ .up, .ret, .read };
    try expect(try answer(r, r.entries[0], word) != try answer(r, r.entries[3], word));
}

fn issue(a: bool, b: bool) !c.Machine {
    var sites = blocks;
    sites[0].down = false;
    sites[1].down = a;
    sites[2].down = false;
    sites[3].down = b;
    if (a and b) sites[3].grant = 2;
    return compile(.{ .sites = &sites, .initial = if (a) 1 else 2 });
}

test "§9.7 infer the supplement from three independently issued machines" {
    var a = try issue(true, false);
    defer a.deinit(alloc);
    var b = try issue(false, true);
    defer b.deinit(alloc);
    var seq = try issue(true, true);
    defer seq.deinit(alloc);
    try equal(12, try distinct(a.entries));
    try equal(12, try distinct(b.entries));
    try equal(19, try distinct(seq.entries));
    const pairs = try alloc.alloc(p.data.context.Pair, 4096);
    defer alloc.free(pairs);
    const reference = try alloc.alloc(u7, 4096);
    defer alloc.free(reference);
    for (pairs, reference, 0..) |*pair, *v, raw| {
        v.* = @bitCast(choice.observe(@intCast(raw)));
        pair.* = .{
            .old = @as(u64, a.entries[raw]) << 32 | b.entries[raw],
            .target = seq.entries[raw],
        };
    }
    try sameKernel(u7, reference, seq.entries);
    var limits = Limits{};
    var supplement = try compiler.compileRefinement(alloc, pairs, &limits);
    defer supplement.deinit();
    const t = supplement.table;
    try equal(16, t.old_count);
    try equal(19, t.joint_count);
    try equal(2, t.alphabet);
    for (pairs) |pair| {
        const saved = try t.save(pair.old, pair.target);
        try equal(pair.target, try t.resolve(pair.old, saved));
    }
    const word = &[_]c.Step{ .ret, .down, .ret, .ret, .ret, .down, .down, .read };
    for ([_]usize{ 0x101, 0x011, 0x003 }) |x| {
        const y = x | if (x == 0x101) @as(usize, 0x600) else @as(usize, 0x300);
        try equal(pairs[x].old, pairs[y].old);
        try fails(error.MissingSupport, t.resolve(pairs[x].old, null));
        try equal(0, try answer(seq, seq.entries[x], word));
        try equal(1, try answer(seq, seq.entries[y], word));
    }
}

const small = c.Source{ .sites = &.{ .{ .width = 1 }, .{ .width = 0 } }, .initial = 1 };

test "§10.3 a direct proposal checks expiration after releasing its last scratch" {
    const Timer = @import("oracle").ExpireOnFree;
    var count = Timer{ .skip = std.math.maxInt(usize) };
    var budget = Limits{};
    var baseline = try compiler.proposePeriodic(count.allocator(), small, &budget);
    defer baseline.deinit();
    const releases = std.math.maxInt(usize) - count.skip;
    try expect(releases > 0);
    for (0..releases) |skip| {
        errdefer std.debug.print("proposal release={d}/{d}\n", .{ skip, releases });
        var timer = Timer{ .skip = skip };
        var limits = Limits{ .expired = &timer.signal };
        if (compiler.proposePeriodic(timer.allocator(), small, &limits)) |issued| {
            var proof = issued;
            defer proof.deinit();
            return error.PublishedAfterExpiration;
        } else |err| try equal(error.Exhausted, err);
        try expect(timer.signal.load(.monotonic));
    }
}

test "§10.3 a shared periodic proposal keeps its proof while the caller reuses the tail" {
    var buffer: [32768]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&buffer);
    const a = region.threadSafeAllocator();
    for (1..9) |prefix| {
        const saved = try a.alloc(u8, prefix);
        defer a.free(saved);
        @memset(saved, 0x77);
        var limits = Limits{};
        var proposal = try compiler.proposePeriodic(a, small, &limits);
        const work = (Limits{}).max_work - limits.max_work;
        const end = region.end_index;
        try expect(end > prefix and end < buffer.len);
        const tail = try a.alloc(u8, buffer.len - end);
        @memset(tail, 0xa5);
        try fails(error.OutOfMemory, compiler.proposePeriodic(a, small, &limits));
        try equal(buffer.len, region.end_index);
        a.free(tail);
        var m = try compiler.verifyPeriodic(a, small, proposal.proof, &limits);
        try equal(1, try answer(m, m.entries[1], &.{ .ret, .read }));
        m.deinit(a);
        try equal(end, region.end_index);
        proposal.deinit();
        try equal(prefix, region.end_index);
        var short = Limits{ .max_work = work - 1 };
        try fails(error.Exhausted, compiler.proposePeriodic(a, small, &short));
        try equal(prefix, region.end_index);
        try expect(std.mem.allEqual(u8, saved, 0x77));
    }
}

fn useMachine(a: std.mem.Allocator) !void {
    var limits = Limits{};
    var m = try compiler.compilePeriodic(a, small, &limits);
    defer m.deinit(a);
    try equal(null, try compiler.distinguishPeriodic(m.cells, 0, 0, &.{}, &limits));
    try equal(1, try answer(m, m.entries[1], &.{ .ret, .read }));
}

test "§9.6 compilation releases the proposal and restores the caller's prefix" {
    try std.testing.checkAllAllocationFailures(alloc, useMachine, .{});
    var buffer: [32768]u8 align(16) = undefined;
    for (1..9) |prefix| {
        var region = std.heap.FixedBufferAllocator.init(&buffer);
        const a = region.allocator();
        const saved = try a.alloc(u8, prefix);
        @memset(saved, 0x95);
        var budget = Limits{};
        var m = try compiler.compilePeriodic(a, small, &budget);
        const used = (Limits{}).max_work - budget.max_work;
        const retained = region.end_index;
        const size = m.storage.len;
        @memset(buffer[retained..], 0xA5);
        try equal(1, try answer(m, m.entries[1], &.{ .ret, .read }));
        m.deinit(a);
        try equal(prefix, region.end_index);
        try equal(prefix + size, retained);
        var short = Limits{ .max_work = used - 1 };
        try fails(error.Exhausted, compiler.compilePeriodic(a, small, &short));
        try equal(prefix, region.end_index);
        try useMachine(a);
        try equal(prefix, region.end_index);
        for (saved) |byte| try equal(0x95, byte);
    }
}
