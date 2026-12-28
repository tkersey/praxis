const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle");
const control = @import("conventional");
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

fn exercise(source: p.language.Scope) !void {
    var bytes: [512]u8 = undefined;
    const compiled = try p.compiler.compileScope(alloc, source, .{}, &bytes);
    const plan = try p.check.admit(alloc, compiled.bytes, compiled.entry.identity, .{});
    defer plan.deinit();
    @memset(&bytes, 0);
    const start = try p.run.enter(plan, compiled.entry);
    const outer = source.target == .outer;
    const split = !outer and (source.show_receiver or source.handlers[0] != source.handlers[1]);
    try equal(if (split) @as(usize, 4) else 3, plan.machine().states.len);
    try equal(3, (try p.run.view(plan, start)).sort);

    for (0..256) |word| {
        var history: [4]u16 = undefined;
        var cut = start;
        var manual = control.Scoped{
            .handlers = source.handlers,
            .outer = outer,
            .show_receiver = source.show_receiver,
        };
        var packed_word = word;
        for (&history, 1..) |*action, n| {
            action.* = @intCast(packed_word & 3);
            packed_word >>= 2;
            const expected = oracle.scoped(
                source.handlers,
                outer,
                source.show_receiver,
                history[0..n],
            );
            try equal(expected.output, manual.step(action.*));
            try equal(expected.phase, manual.phase());
            const direct = try p.run.step(plan, cut, action.*);
            var saved: [p.run.cut_size]u8 = undefined;
            const restored = try p.run.restore(plan, try p.run.freeze(plan, cut, &saved));
            try equal(direct, try p.run.step(plan, restored, action.*));
            try equal(expected.output, direct.output);
            try equal(expected.phase, (try p.run.view(plan, direct.cut)).sort);
            if (expected.output == 0) try equal(cut, direct.cut);
            cut = direct.cut;
        }
    }
}

test "P1.5 scoped suffix routes through the selected installation and preserves outer calls" {
    for (0..64) |bits| {
        for ([_]bool{ false, true }) |outer| {
            for ([_]bool{ false, true }) |show| {
                try exercise(.{
                    .handlers = .{ @truncate(bits), @truncate(bits >> 2), @truncate(bits >> 4) },
                    .target = if (outer) .outer else .scoped,
                    .show_receiver = show,
                });
            }
        }
    }
}

test "equal answers do not identify a receiver when the observer can see the installation" {
    var source = p.language.Scope{
        .handlers = .{ 1, 1, 1 },
        .target = .scoped,
        .show_receiver = true,
    };
    var bytes: [512]u8 = undefined;
    const compiled = try p.compiler.compileScope(alloc, source, .{}, &bytes);
    const plan = try p.check.admit(alloc, compiled.bytes, compiled.entry.identity, .{});
    defer plan.deinit();
    const start = try p.run.enter(plan, compiled.entry);
    const kept = (try p.run.step(plan, start, 0)).cut;
    const changed = (try p.run.step(plan, start, 1)).cut;
    try equal(2, (try p.run.step(plan, kept, 2)).output);
    try equal(4, (try p.run.step(plan, changed, 2)).output);
    source.show_receiver = false;
    const hidden = try p.compiler.compileScope(alloc, source, .{}, &bytes);
    try fails(error.WrongPlan, p.run.enter(plan, hidden.entry));
    try fails(error.Exhausted, p.compiler.compileScope(alloc, source, .{ .max_work = 0 }, &bytes));
    try fails(error.ShortOutput, p.compiler.compileScope(alloc, source, .{}, bytes[0..1]));
}

test "scoped scratch is reusable after short output and exhausted derivation" {
    var storage: [256]u8 align(16) = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    const scratch = region.allocator();
    for ([_]bool{ false, true }) |show| {
        const source = p.language.Scope{
            .handlers = .{ 1, 1, 1 },
            .target = .scoped,
            .show_receiver = show,
        };
        var out: [512]u8 = @splat(0xa5);
        try fails(error.ShortOutput, p.compiler.compileScope(scratch, source, .{}, out[0..1]));
        try equal(0, region.end_index);
        try fails(
            error.Exhausted,
            p.compiler.compileScope(scratch, source, .{ .max_work = 30 }, &out),
        );
        for (out) |byte| try equal(0xa5, byte);
        const compiled = try p.compiler.compileScope(scratch, source, .{}, &out);
        const plan = try p.check.admit(alloc, compiled.bytes, compiled.entry.identity, .{});
        defer plan.deinit();
        _ = try p.run.enter(plan, compiled.entry);
        try equal(0, region.end_index);
    }
}

test "an independent scope check detects a changed receipt, recipient, target or partition" {
    const verify = p.compiler.verifyScope;
    const source = p.language.Scope{
        .handlers = .{ 1, 1, 3 },
        .target = .scoped,
        .show_receiver = true,
    };
    var out: [512]u8 = undefined;
    const compiled = try p.compiler.compileScope(alloc, source, .{}, &out);
    const plan = try p.check.admit(alloc, compiled.bytes, compiled.entry.identity, .{});
    defer plan.deinit();
    var rows = plan.machine().states[0..4].*;
    var edges = plan.machine().edges[0..16].*;
    const machine = p.data.Machine{ .states = &rows, .edges = &edges, .action_count = 4 };
    const map = [_]u32{ 0, 1, 2, 3 };
    var limits = p.data.DerivationLimits{};
    const start = limits.max_work;
    try verify(source, machine, &map, &limits);
    const cost = start - limits.max_work;
    for (&rows) |*row| {
        row.sort +%= 1;
        try fails(error.InvalidCertificate, verify(source, machine, &map, &limits));
        row.sort -%= 1;
        row.view ^= 1;
        try fails(error.InvalidCertificate, verify(source, machine, &map, &limits));
        row.view ^= 1;
    }
    for (&edges) |*edge| {
        edge.output ^= 1;
        try fails(error.InvalidCertificate, verify(source, machine, &map, &limits));
        edge.output ^= 1;
        edge.target ^= 1;
        try fails(error.InvalidCertificate, verify(source, machine, &map, &limits));
        edge.target ^= 1;
    }
    try fails(error.InvalidCertificate, verify(source, machine, &.{ 0, 1, 1, 2 }, &limits));
    try fails(error.InvalidCertificate, verify(source, machine, &.{ 0, 2, 1, 3 }, &limits));
    var hidden = source;
    hidden.show_receiver = false;
    try fails(error.InvalidCertificate, verify(hidden, machine, &map, &limits));
    var outer = source;
    outer.target = .outer;
    try fails(error.InvalidCertificate, verify(outer, machine, &map, &limits));
    var short = p.data.DerivationLimits{ .max_work = cost - 1 };
    try fails(error.Exhausted, verify(source, machine, &map, &short));
    var exact = p.data.DerivationLimits{ .max_work = cost };
    try verify(source, machine, &map, &exact);
    try equal(0, exact.max_work);
}
