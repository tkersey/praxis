const std = @import("std");
const p = @import("praxis");
const l = p.language;
const a = std.testing.allocator;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;

test "transpose literals, erased and repeated arguments and all Boolean operators" {
    const programs = [_]l.Term{
        try l.Term.init(&.{.zero}),
        try l.Term.init(&.{.one}),
        try l.Term.init(&.{ .reply, .second, .negate }),
        try l.Term.init(&.{ .zero, .first, .reply, .either }),
        try l.Term.init(&.{ .reply, .second, .first, .reply, .second, .both }),
        try l.Term.init(&.{ .reply, .first, .reply, .first, .xor_bits }),
        l.Term.xor(),
    };
    for (programs) |program| {
        const port = try p.law.derive(program);
        for (0..4) |x| for (0..4) |y| {
            const left = try program.evaluate(@intCast(x), @intCast(y), 0);
            const right = try program.evaluate(@intCast(x), @intCast(y), 1);
            const mask = (@as(u8, 1) << left) | (@as(u8, 4) << right);
            try equal(mask, port.demands[x][y]);
        };
        for (0..4) |visible| {
            var product = try p.compiler.compile(
                a,
                program,
                .{ .profile = .amend, .visible = @intCast(visible) },
                .{},
            );
            defer product.deinit();
            try product.verify();
        }
    }
}

test "the certificate binds the particular source, encoder, observation, target and output" {
    var product = try p.compiler.compile(a, l.Term.xor(), .{ .profile = .activate }, .{});
    defer product.deinit();
    const valid = try product.identity();
    product.promise.visible = 1;
    try reject(error.InvalidCertificate, product.identity());
    product.promise.visible = 3;
    const classes = @constCast(product.quotient.classes);
    const first = classes[0];
    classes[0] = classes[5];
    try reject(error.InvalidCertificate, product.verify());
    classes[0] = first;
    const t = product.quotient.machine;
    const states = @constCast(t.states);
    states[0].view ^= 1;
    try reject(error.InvalidCertificate, product.verify());
    states[0].view ^= 1;
    const edges = @constCast(t.edges);
    edges[0].output ^= 1;
    try reject(error.InvalidCertificate, product.verify());
    edges[0].output ^= 1;
    edges[0].target ^= 1;
    try reject(error.InvalidCertificate, product.verify());
    edges[0].target ^= 1;
    try equal(valid, try product.identity());
    try reject(error.InvalidBinding, product.entry(4, 0));
}

test "tiny budgets yield no claimed plan and the unoptimized source still runs" {
    const term = l.Term.xor();
    const promise = l.Promise{ .profile = .amend };
    var cancel = std.atomic.Value(bool).init(true);
    for ([_]p.quotient.Limits{
        .{ .max_states = 63 },
        .{ .max_edges = 4607 },
        .{ .max_work = 0 },
        .{ .max_proof_bytes = 1 },
        .{ .max_frontier_bytes = 1 },
        .{ .expired = &cancel },
    }) |limits| {
        try reject(error.Exhausted, p.compiler.compile(a, term, promise, limits));
    }
    const open = try l.Residual.enter(term, 10);
    const partial = try open.bind(.first, .{ .values = .{ 1, 1 } });
    const waiting = try partial.bind(.second, .{ .values = .{ 0, 0 } });
    try equal(1, (try (try waiting.respond(0)).status()).returned);
}

fn inspectionFits(term: l.Term, work: u64) !bool {
    var product = p.compiler.compile(
        a,
        term,
        .{ .profile = .inspect },
        .{ .max_work = work },
    ) catch |err| switch (err) {
        error.Exhausted => return false,
        else => return err,
    };
    defer product.deinit();
    return true;
}

fn inspectionCost(term: l.Term) !u64 {
    var lo: u64 = 0;
    var hi: u64 = 1 << 16;
    try std.testing.expect(try inspectionFits(term, hi));
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (try inspectionFits(term, mid)) hi = mid else lo = mid;
    }
    return hi;
}

test "one budget covers binding, lowering, refinement and independent source verification" {
    var ops: [64]l.Op = @splat(.negate);
    ops[0] = .zero;
    const long = try l.Term.init(&ops);
    const short = try l.Term.init(&.{.one});
    try std.testing.expect(!try inspectionFits(long, 765));
    const threshold = try inspectionCost(long);
    const visits_per_op = 2 + 2 + 2 + 2 * 4 * 4 * 2;
    try equal(visits_per_op * (ops.len - 1), threshold - try inspectionCost(short));
    try std.testing.expect(!try inspectionFits(long, threshold - 1));
    try std.testing.expect(try inspectionFits(long, threshold));
}

test "the sole refinement frontier is three u32 arrays over reachable rows" {
    for ([_]l.Profile{ .inspect, .activate, .remove, .amend }) |profile| {
        const n: usize = if (profile == .inspect) 64 else 256;
        const bytes = n * 3 * @sizeOf(u32);
        const promise = l.Promise{ .profile = profile };
        try reject(
            error.Exhausted,
            p.compiler.compile(a, l.Term.xor(), promise, .{ .max_frontier_bytes = bytes - 1 }),
        );
        var product = try p.compiler.compile(
            a,
            l.Term.xor(),
            promise,
            .{ .max_frontier_bytes = bytes },
        );
        defer product.deinit();
        try equal(n, product.quotient.classes.len);
        try product.verify();
    }
}

test "fixed workspace handles late exhaustion and repeated emission" {
    const term = l.Term.xor();
    const promise = l.Promise{ .profile = .amend };
    var storage: [65536]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = region.allocator();
    const prefix = try alloc.alloc(u8, 3);
    defer alloc.free(prefix);
    @memset(prefix, 0xa5);
    var lo: u64 = 0;
    var hi: u64 = 1 << 20;
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (p.compiler.compile(alloc, term, promise, .{ .max_work = mid })) |product| {
            var compiled = product;
            compiled.deinit();
            hi = mid;
        } else |err| {
            try equal(error.Exhausted, err);
            lo = mid;
        }
        try equal(prefix.len, region.end_index);
    }
    try reject(error.Exhausted, p.compiler.compile(alloc, term, promise, .{ .max_work = lo }));
    for (0..2) |_| {
        var product = try p.compiler.compile(alloc, term, promise, .{ .max_work = hi });
        _ = try product.entry(0, 15);
        product.deinit();
        try equal(prefix.len, region.end_index);
        var result = try p.amendments.compile(alloc, 4, .remove, .{});
        result.deinit();
        try equal(prefix.len, region.end_index);
    }
    var held = try p.compiler.compile(alloc, term, promise, .{});
    const row_size = @sizeOf(p.data.State) +
        @as(usize, held.quotient.machine.action_count) * @sizeOf(p.data.Edge);
    try std.testing.expect(region.end_index <= storage.len - held.quotient.classes.len * row_size);
    const live = try alloc.alloc(u8, 8);
    @memset(live, 0x5a);
    const end = region.end_index;
    held.deinit();
    try equal(end, region.end_index);
    for (prefix) |byte| try equal(0xa5, byte);
    for (live) |byte| try equal(0x5a, byte);
    alloc.free(live);
}

test "the pre-binding offer fixes the selected singleton support and exact source" {
    var budget = p.data.DerivationLimits{};
    const term = l.Term.xor();
    const promise = l.Promise{ .profile = .activate, .visible = 0 };
    const offer = try p.compiler.prepare(term, promise, &budget);
    try equal(try term.binding(promise), offer.binding);
    try equal(try p.law.derive(term), offer.port);
    const issued = budget.max_work;

    var fail = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    for (0..4) |x| for (0..4) |y| for (0..8) |bit| {
        var wrong = offer;
        wrong.port.demands[x][y] ^= @as(u8, 1) << @intCast(bit);
        try reject(error.InvalidCertificate, wrong.compile(fail.allocator(), &budget));
    };
    var crossed = offer;
    crossed.promise.visible = 3;
    try reject(error.InvalidCertificate, crossed.compile(fail.allocator(), &budget));
    try std.testing.expect(!fail.has_induced_failure);
    var product = try offer.compile(a, &budget);
    defer product.deinit();
    try std.testing.expect(budget.max_work < issued);
    try equal(offer.binding, (try product.identity()).binding);
    try equal(try product.entry(0, 0), try product.entry(1, 0));
    try std.testing.expect((try product.entry(0, 5)).class != (try product.entry(1, 5)).class);
}

test "the selected singleton covers are checked even when the runtime is unchanged" {
    var product = try p.compiler.compile(a, l.Term.xor(), .{
        .profile = .activate,
        .visible = 0,
    }, .{});
    defer product.deinit();
    const valid = try product.entry(0, 5);
    for (&product.selected.demands) |*row| for (row) |*group| {
        const saved = group.*;
        for (0..8) |bit| {
            group.* = saved ^ (@as(u8, 1) << @intCast(bit));
            try reject(error.InvalidCertificate, product.encoder());
        }
        group.* = saved;
    };
    try equal(valid, try product.entry(0, 5));
}

test "staged and one-shot issuing consume the same work and produce the same artifact" {
    const term = l.Term.xor();
    for ([_]l.Profile{ .inspect, .activate, .remove, .amend }) |profile| {
        const promise = l.Promise{ .profile = profile };
        var left = p.data.DerivationLimits{};
        const offer = try p.compiler.prepare(term, promise, &left);
        var staged = try offer.compile(a, &left);
        defer staged.deinit();
        const work = (p.data.DerivationLimits{}).max_work - left.max_work;
        try reject(
            error.Exhausted,
            p.compiler.compile(a, term, promise, .{ .max_work = work - 1 }),
        );
        var direct = try p.compiler.compile(a, term, promise, .{ .max_work = work });
        defer direct.deinit();
        try equal(try staged.encoder(), try direct.encoder());
    }
}
