const std = @import("std");
const p = @import("praxis");
const d = p.data;
const Source = p.law.context.Late;
const compile = p.compiler.context.compileLate;
const verify = p.compiler.context.verifyLate;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;
const example = Source{ .tables = &.{ 193, 59 } };

test "§7.1 only the declared generator and nonempty ordered families have a late binding" {
    var budget = d.DerivationLimits{};
    const ids: [257]u8 = @splat(0);
    try reject(error.InvalidFamily, compile(alloc, .{ .tables = &.{} }, &budget));
    try reject(error.InvalidFamily, compile(alloc, .{ .tables = &ids }, &budget));
    try reject(error.InvalidFamily, compile(alloc, .{ .tables = &.{0}, .controls = 0 }, &budget));
    try reject(error.InvalidFamily, compile(alloc, .{ .tables = &.{0}, .controls = 3 }, &budget));
    try reject(error.InvalidTable, compile(alloc, .{ .tables = &.{4}, .controls = 1 }, &budget));
    var source = example;
    source.generator.body = .{ .previous, .previous };
    try reject(error.InvalidGenerator, compile(alloc, source, &budget));
    source.generator.body = .{ .{ .consume = .{ 0, 1 } }, .previous };
    try reject(error.UnsupportedGenerator, compile(alloc, source, &budget));
    source.generator.body = .{ .previous, .{ .consume = .{ 1, 0 } } };
    try reject(error.UnsupportedGenerator, compile(alloc, source, &budget));
    var image = try compile(alloc, .{ .tables = ids[0..256] }, &budget);
    defer image.deinit();
    const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    var state = p.run.context.Late.initial(plan);
    try reject(error.InvalidSelector, state.finish(65535));
    try reject(error.InvalidSelector, state.finish(256));
    try equal(false, try state.finish(255));
}

test "§7.2 reachable redundant table 1 simulates but cannot certify minimality" {
    const open = d.State{ .sort = 0, .view = 0 };
    const done = d.State{ .sort = 1, .view = 0 };
    const zero = d.Edge{ .output = 0, .target = 0 };
    const one = d.Edge{ .output = 0, .target = 1 };
    const no = d.Edge{ .output = 1, .target = 2 };
    const stop = d.Edge{ .output = 3, .target = 2 };
    const raw = d.Machine{
        .states = &.{ open, open, done },
        .action_count = 3,
        .edges = &.{ one, zero, no, zero, zero, no, stop, stop, stop },
    };
    const source = Source{ .tables = &.{1} };
    const identity = [_]u32{ 0, 1, 2 };
    try p.quotient.verify(raw, raw, &identity);
    var limits = d.DerivationLimits{};
    try reject(error.InvalidCertificate, verify(alloc, source, raw, &identity, &limits));
    var minimum = try p.quotient.minimize(alloc, raw, .{});
    defer minimum.deinit();
    try verify(alloc, source, minimum.machine, minimum.classes, &limits);
    try reject(
        error.InvalidCertificate,
        verify(alloc, source, minimum.machine, &.{ 1, 0, 1 }, &limits),
    );
    try reject(
        error.InvalidCertificate,
        verify(alloc, source, minimum.machine, &.{ 0, 1 }, &limits),
    );
    try reject(
        error.InvalidCertificate,
        verify(alloc, source, minimum.machine, &.{ 0, 0, 0, 1 }, &limits),
    );
    try reject(
        error.InvalidCertificate,
        verify(alloc, .{ .tables = &.{193} }, minimum.machine, minimum.classes, &limits),
    );
    var wrong = minimum.machine;
    var changed = wrong.edges[0..6].*;
    wrong.edges = &changed;
    for (&changed) |*edge| {
        const old = edge.*;
        edge.target ^= 1;
        try reject(
            error.InvalidCertificate,
            verify(alloc, source, wrong, minimum.classes, &limits),
        );
        edge.* = old;
        edge.output ^= 1;
        try reject(
            error.InvalidCertificate,
            verify(alloc, source, wrong, minimum.classes, &limits),
        );
        edge.* = old;
    }
    changed[0].target = 1;
    const binding = try source.binding();
    const bytes = try p.check.encode(alloc, wrong, binding);
    defer alloc.free(bytes);
    try reject(
        error.InvalidLatePlan,
        p.run.context.admitLate(alloc, bytes, try p.check.identity(wrong, binding), .{}),
    );
}

fn issueAndRead(a: std.mem.Allocator) !void {
    var limits = d.DerivationLimits{};
    var image = try compile(a, example, &limits);
    defer image.deinit();
    const plan = try p.run.context.admitLate(a, image.bytes, image.expected, .{});
    defer plan.deinit();
    var state = p.run.context.Late.initial(plan);
    try state.push(.a);
    try state.push(.b);
    try state.push(.b);
    try equal(true, try state.finish(0));
}

test "§10.3 issue and admit release every allocation on failure" {
    try std.testing.checkAllAllocationFailures(alloc, issueAndRead, .{});
}

fn fits(size: usize, buffer: []u8) !bool {
    var fixed = std.heap.FixedBufferAllocator.init(buffer[0..size]);
    const result = issueAndRead(fixed.allocator());
    try equal(0, fixed.end_index);
    result catch |err| switch (err) {
        error.OutOfMemory => return false,
        else => return err,
    };
    return true;
}

test "§10.3 detached issue returns the fixed buffer at exact capacity and one byte short" {
    var bytes: [32769]u8 align(8) = undefined;
    for (0..8) |offset| {
        const buffer = bytes[offset..];
        var low: usize = 0;
        var high = buffer.len;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (try fits(mid, buffer)) high = mid else low = mid;
        }
        try equal(false, try fits(low, buffer));
        try equal(true, try fits(high, buffer));
    }
}

test "§10.3 all passes share the remaining work and honor exact resource limits" {
    var limits = d.DerivationLimits{};
    var image = try compile(alloc, example, &limits);
    defer image.deinit();
    const used = (d.DerivationLimits{}).max_work - limits.max_work;
    const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    var pending = p.run.context.Late.initial(plan);
    try pending.push(.a);
    var cancelled = std.atomic.Value(bool).init(true);
    var stopped = d.DerivationLimits{ .expired = &cancelled };
    try reject(error.Exhausted, compile(alloc, example, &stopped));
    const fields = .{
        "max_states",
        "max_edges",
        "max_proof_bytes",
        "max_frontier_bytes",
        "max_work",
    };
    inline for (fields) |field| {
        var low: u64 = 0;
        var high: u64 = if (comptime std.mem.eql(u8, field, "max_work"))
            used
        else
            @field(limits, field);
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            var trial = d.DerivationLimits{};
            @field(trial, field) = @intCast(mid);
            if (compile(alloc, example, &trial)) |issued| {
                var owned = issued;
                owned.deinit();
                high = mid;
            } else |err| {
                try equal(error.Exhausted, err);
                low = mid;
            }
        }
        var at = d.DerivationLimits{};
        @field(at, field) = @intCast(high);
        const before = at.max_work;
        var same = try compile(alloc, example, &at);
        defer same.deinit();
        try std.testing.expectEqualSlices(u8, image.bytes, same.bytes);
        try equal(used, before - at.max_work);
        try equal(image.report, same.report);
        if (comptime std.mem.eql(u8, field, "max_frontier_bytes")) {
            try equal(high, image.report.frontier_bytes);
        }
        if (comptime std.mem.eql(u8, field, "max_proof_bytes")) {
            try equal(high, image.report.proof_bytes);
        }
        var short = d.DerivationLimits{};
        @field(short, field) = @intCast(low);
        try reject(error.Exhausted, compile(alloc, example, &short));
    }
    try pending.push(.b);
    try pending.push(.b);
    try equal(true, try pending.finish(0));
}
