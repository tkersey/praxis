const std = @import("std");
const p = @import("praxis");
const equal = std.testing.expectEqual;

pub fn main(init: std.process.Init) !void {
    var heap = std.heap.SafeAllocator.init(init.gpa, .{});
    defer if (heap.deinit() != 0) @panic("leaked allocation");
    const alloc = heap.allocator();
    const term = try p.language.Term.init(&.{ .reply, .second, .first });
    const erased = try p.language.Term.init(&.{ .reply, .second, .first, .zero, .both });
    const promise = p.language.Promise{ .profile = .amend };
    var budget = p.data.DerivationLimits{};
    const original = try p.compiler.prepare(term, promise, &budget);
    var valid = try original.compile(alloc, &budget);
    defer valid.deinit();

    var rng = std.Random.DefaultPrng.init(0x15428);
    var sites = [_]usize{ 1, 2 };
    rng.random().shuffle(usize, &sites);
    for (sites) |pc| {
        errdefer std.debug.print("disconnected instruction {d}\n", .{pc});
        p.law.disconnected = term.code[pc];
        defer p.law.disconnected = null;
        const offer = try p.compiler.prepare(term, promise, &budget);
        try equal(term, offer.term);
        try equal(promise, offer.promise);
        try equal(original.binding, offer.binding);
        const x: u2 = if (term.code[pc] == .first) 0 else 1;
        const y: u2 = 1 - x;
        try equal(5, original.port.demands[x][y]);
        try equal(9, offer.port.demands[x][y]);
        try equal(0, try offer.term.evaluate(x, y, 1));
        var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try std.testing.expectError(
            error.InvalidCertificate,
            offer.compile(fail.allocator(), &budget),
        );
        try std.testing.expect(!fail.has_induced_failure);

        var neighbor = try p.compiler.compile(alloc, erased, promise, .{});
        defer neighbor.deinit();
        const machine = neighbor.quotient.machine;
        const armed = try machine.transition((try neighbor.entry(x, 5)).class, y);
        try equal(1, armed.output);
        try equal(9, (try machine.transition(armed.target, 5)).output);
        try std.Io.File.stdout().writeStreamingAll(init.io, "checked transfer\n");
    }
}
