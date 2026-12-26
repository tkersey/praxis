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
            var product = try p.compiler.compile(a, program, .{ .profile = .amend, .visible = @intCast(visible) }, .{});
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
    for ([_]p.quotient.Limits{ .{ .max_states = 63 }, .{ .max_edges = 4607 }, .{ .max_work = 0 }, .{ .max_proof_bytes = 1 }, .{ .max_frontier_bytes = 1 }, .{ .expired = &cancel } }) |limits| {
        try reject(error.Exhausted, p.compiler.compile(a, term, promise, limits));
    }
    const open = try l.Residual.enter(term, 10);
    const partial = try open.bind(.first, .{ .values = .{ 1, 1 } });
    const waiting = try partial.bind(.second, .{ .values = .{ 0, 0 } });
    try equal(1, (try (try waiting.respond(0)).status()).returned);
}
