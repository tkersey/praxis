const std = @import("std");
const p = @import("praxis");
const c = p.data.context.periodic;
const compiler = p.compiler.context;
const Limits = p.data.DerivationLimits;
const alloc = std.testing.allocator;
const fails = std.testing.expectError;
const equal = std.testing.expectEqual;

fn reject(source: c.Source, proof: c.Proof) !void {
    var limits = Limits{};
    try fails(error.InvalidCertificate, compiler.verifyPeriodic(alloc, source, proof, &limits));
}

test "§9.6 each typed cell must replay even outside the issued machine" {
    const source = c.Source{
        .sites = &.{ .{ .width = 2 }, .{ .width = 0, .grant = 1 } },
        .initial = 1,
        .cleanup = .{ .up, .up },
        .read = &.{ 0, 1, 2 },
    };
    var limits = Limits{};
    var proposal = try compiler.proposePeriodic(alloc, source, &limits);
    defer proposal.deinit();
    const layers = try alloc.dupe(c.Layer, proposal.proof.layers);
    defer alloc.free(layers);
    const cells = try alloc.dupe(c.Cell, proposal.proof.cells);
    defer alloc.free(cells);
    std.mem.reverse(c.Layer, layers);
    const proof = c.Proof{ .layers = layers, .cells = cells };
    var machine = try compiler.verifyPeriodic(alloc, source, proof, &limits);
    defer machine.deinit(alloc);
    try equal(22, machine.cells.len);
    try std.testing.expect(machine.cells.len < proof.cells.len);
    for (cells) |*cell| {
        inline for (.{ "read", "up", "down", "ret" }) |field| {
            @field(cell, field) ^= 1;
            try reject(source, proof);
            @field(cell, field) ^= 1;
        }
        cell.sort.depth ^= 1;
        try reject(source, proof);
        cell.sort.depth ^= 1;
    }
    var changed = source;
    changed.cleanup = .{ .reset, .pred };
    try reject(changed, proof);
    try reject(source, .{ .layers = layers[1..], .cells = cells });
}

const parity = c.Source{ .sites = &.{.{ .width = 0 }}, .initial = 0 };
const root = c.Sort{ .site = 0, .remaining = 0, .depth = 0 };
const odd = c.Cell{ .sort = root, .read = 1, .up = 1 };
const even = c.Cell{ .sort = root, .read = 0, .up = 0 };

fn stream(comptime row: []const u32) c.Proof {
    return comptime c.Proof{
        .layers = &.{.{ .sort = root, .rows = &.{row} }},
        .cells = &.{ odd, even },
    };
}

test "§9.6 a redundant prefix may repeat IDs but cannot introduce equivalent states" {
    var limits = Limits{};
    var row: [280]u32 = undefined;
    for (&row, 0..) |*id, n| id.* = @intCast(1 - n % 2);
    const layer = c.Layer{ .sort = root, .rows = &.{&row} };
    const proof = c.Proof{ .layers = &.{layer}, .cells = &.{ odd, even } };
    var machine = try compiler.verifyPeriodic(alloc, parity, proof, &limits);
    defer machine.deinit(alloc);
    try equal(2, machine.cells.len);
    try equal(0, machine.cells[machine.entries[0]].read);
    row[275] = 1;
    try reject(parity, proof);

    var clone = even;
    clone.up = 2;
    try reject(parity, .{
        .layers = &.{.{ .sort = root, .rows = &.{&.{ 3, 2, 1, 0 }} }},
        .cells = &.{ odd, even, odd, clone },
    });
}

test "§9.6 reject malformed domains before following foreign IDs" {
    const good = stream(&.{ 1, 0 });
    var limits = Limits{};
    var source = parity;
    source.read = &.{};
    try fails(error.InvalidSource, compiler.verifyPeriodic(alloc, source, good, &limits));
    source = .{ .sites = &.{.{ .width = 0, .grant = 0 }}, .initial = 0 };
    try fails(error.InvalidSource, compiler.verifyPeriodic(alloc, source, good, &limits));
    const layer = good.layers[0];
    try reject(parity, .{ .layers = &.{ layer, layer }, .cells = good.cells });
    try reject(parity, .{ .layers = good.layers, .cells = &.{ odd, even, odd } });
    inline for ([_][]const u32{ &.{}, &.{1}, &.{ 1, c.none }, &.{ 2, 0 } }) |row| {
        try reject(parity, stream(row));
    }
    var bad = layer;
    bad.rows = &.{};
    try reject(parity, .{ .layers = &.{bad}, .cells = good.cells });
    inline for (.{ "site", "depth", "remaining" }) |field| {
        bad = layer;
        @field(bad.sort, field) = 255;
        try reject(parity, .{ .layers = &.{bad}, .cells = good.cells });
    }
}

test "§9.6 proof limits and late exhaustion leave caller storage intact" {
    const proof = stream(&.{ 1, 0 });
    var data: [256]u8 align(8) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(data[1..]);
    const a = fixed.allocator();
    var limits = Limits{
        .max_pairs = 1,
        .max_edges = 2,
        .max_states = 2,
        .max_proof_bytes = @sizeOf(c.Layer) + @sizeOf([]const u32) + 2 * (@sizeOf(c.Cell) + 4),
    };
    const start = limits.max_work;
    var machine = try compiler.verifyPeriodic(a, parity, proof, &limits);
    machine.deinit(a);
    try equal(0, fixed.end_index);
    limits.max_work = start - limits.max_work;
    const fields = .{ "max_pairs", "max_edges", "max_states", "max_proof_bytes", "max_work" };
    inline for (fields) |field| {
        var short = limits;
        @field(short, field) -= 1;
        try fails(error.Exhausted, compiler.verifyPeriodic(a, parity, proof, &short));
        try equal(0, fixed.end_index);
    }
    var expired = std.atomic.Value(bool).init(true);
    limits.expired = &expired;
    try fails(error.Exhausted, compiler.verifyPeriodic(a, parity, proof, &limits));
    limits.expired = null;
    limits.max_frontier_bytes = 1;
    try fails(error.Exhausted, compiler.verifyPeriodic(a, parity, proof, &limits));
    try equal(0, fixed.end_index);
}

test "§10.3 checking spends work on source sites even before rejecting an empty proof" {
    const empty = c.Proof{ .layers = &.{}, .cells = &.{} };
    var sites: [31]c.Site = @splat(.{ .width = 1 });
    for (1..sites.len + 1) |n| {
        sites[n - 1].width = 0;
        defer sites[n - 1].width = 1;
        const source = c.Source{ .sites = sites[0..n], .initial = 0 };
        var short = Limits{ .max_work = n - 1 };
        try fails(error.Exhausted, compiler.verifyPeriodic(alloc, source, empty, &short));
        var exact = Limits{ .max_work = n };
        try fails(error.InvalidCertificate, compiler.verifyPeriodic(alloc, source, empty, &exact));
        try equal(0, exact.max_work);
    }
}

test "§10.3 cancellation on any release before publication prevents issuing the machine" {
    const Timer = @import("oracle").ExpireOnFree;
    var sites = [_]c.Site{ .{ .width = 1 }, .{ .width = 1 }, .{ .width = 0 } };
    for (0..sites.len) |first| {
        const source = c.Source{ .sites = sites[first..], .initial = @intCast(first) };
        var counter = Timer{ .skip = std.math.maxInt(usize) };
        var budget = Limits{};
        var baseline = try compiler.compilePeriodic(counter.allocator(), source, &budget);
        defer baseline.deinit(counter.allocator());
        const releases = std.math.maxInt(usize) - counter.skip;
        try std.testing.expect(releases > 0);
        for (0..releases) |skip| {
            errdefer std.debug.print("first={d}, release={d}/{d}\n", .{ first, skip, releases });
            var timer = Timer{ .skip = skip };
            var limits = Limits{ .expired = &timer.signal };
            if (compiler.compilePeriodic(timer.allocator(), source, &limits)) |issued| {
                var machine = issued;
                defer machine.deinit(timer.allocator());
                return error.PublishedAfterExpiration;
            } else |err| try equal(error.Exhausted, err);
            try std.testing.expect(timer.signal.load(.monotonic));
        }
        var run = p.run.context.Periodic{
            .cells = baseline.cells,
            .state = baseline.entries[0],
        };
        try equal(0, (try run.step(.read)).?);
    }
}

test "§17.2 unreachable control cannot introduce another identity for the same stream" {
    const later = c.Sort{ .site = 1, .remaining = 0, .depth = 0 };
    var word: [255]u8 = undefined;
    var tail: [256]u32 = undefined;
    var entry: [255]u32 = undefined;
    var cells: [511]c.Cell = undefined;
    for ([_]usize{ 2, 1, 3, 4, 17, 255 }) |period| {
        errdefer std.debug.print("period={d}\n", .{period});
        const source = c.Source{
            .sites = &.{ .{ .width = 1 }, .{ .width = 0 } },
            .initial = 0,
            .cleanup = .{ .up, .up },
            .read = word[0..period],
        };
        const row = entry[0..period];
        const layers = [_]c.Layer{
            .{ .sort = root, .rows = &.{ row, row } },
            .{ .sort = later, .rows = &.{tail[0 .. period + 1]} },
        };
        for (0..period) |i| {
            const next: u32 = @intCast((i + 1) % period);
            word[i] = @intCast(i);
            tail[i] = @intCast(i);
            entry[i] = @intCast(period + i);
            cells[i] = .{ .sort = later, .read = word[i], .up = next };
            cells[period + i] = .{
                .sort = root,
                .read = word[i],
                .up = @intCast(period + next),
                .ret = next,
            };
        }
        tail[period] = 0;
        const n = period * 2;
        var limits = Limits{};
        var machine = try compiler.verifyPeriodic(alloc, source, .{
            .layers = &layers,
            .cells = cells[0..n],
        }, &limits);
        defer machine.deinit(alloc);
        try equal(n, machine.cells.len);
        tail[0] = @intCast(n);
        cells[n] = cells[0];
        try reject(source, .{ .layers = &layers, .cells = cells[0 .. n + 1] });
    }
}
