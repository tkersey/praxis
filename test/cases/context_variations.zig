const std = @import("std");
const p = @import("praxis");
const d = p.data.context.periodic;
const Periodic = p.run.context.Periodic;
const oracle = @import("oracle").periodic;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

fn lower(program: oracle.Program, sites: *[6]d.Site) d.Source {
    const used = sites[0 .. program.blocks.len + 1];
    for (used, 0..) |*site, i| {
        site.* = .{
            .width = if (i == program.blocks.len) 0 else program.blocks[i],
            .down = (program.allowed >> @intCast(i)) & 1 != 0,
            .grant = program.grants[i],
        };
    }
    var cleanup: [2]d.Op = undefined;
    for (&cleanup, program.actions) |*op, action| {
        op.* = switch (action) {
            .stay => .keep,
            .inc => .up,
            .dec => .pred,
            .clear => .reset,
        };
    }
    return .{
        .sites = used,
        .initial = program.initial,
        .read = program.word,
        .cleanup = cleanup,
    };
}

const Bijection = struct {
    image: []u32,
    used: []bool,

    fn pair(b: Bijection, expected: u16, actual: u32) !void {
        if (expected == oracle.absent) return equal(d.none, actual);
        try expect(actual < b.used.len);
        if (b.image[expected] != d.none) return equal(b.image[expected], actual);
        try expect(!b.used[actual]);
        b.image[expected] = actual;
        b.used[actual] = true;
    }
};

fn checkStep(
    kernel: oracle.Kernel,
    image: []const u32,
    id: u16,
    run: *Periodic,
    action: d.Step,
) !u16 {
    const row = kernel.rows[id];
    const target = switch (action) {
        .up => row.edges[0],
        .down => row.edges[1],
        .ret => row.edges[2],
        .read => id,
    };
    const result = run.step(action);
    if (target == oracle.absent) {
        try std.testing.expectError(error.Refused, result);
    } else {
        const output: ?u8 = if (action == .read) row.read else null;
        try equal(output, try result);
    }
    const next = if (target == oracle.absent) id else target;
    try equal(image[next], run.state);
    return next;
}

fn compare(program: oracle.Program) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const kernel = try oracle.interpret(scratch, program);
    var sites: [6]d.Site = undefined;
    var limits: p.data.DerivationLimits = .{};
    var machine = try p.compiler.context.compilePeriodic(alloc, lower(program, &sites), &limits);
    defer machine.deinit(alloc);

    try equal(kernel.entries.len, machine.entries.len);
    try equal(kernel.rows.len, machine.cells.len);
    const map = Bijection{
        .image = try scratch.alloc(u32, kernel.rows.len),
        .used = try scratch.alloc(bool, machine.cells.len),
    };
    @memset(map.image, d.none);
    @memset(map.used, false);
    for (kernel.entries, machine.entries) |a, b| try map.pair(a, b);
    for (kernel.rows, map.image, 0..) |row, image, id| {
        try expect(image != d.none);
        const cell = machine.cells[image];
        try equal(row.site, cell.sort.site);
        try equal(row.depth, cell.sort.depth);
        try equal(row.budget, cell.sort.remaining);
        try equal(row.read, cell.read);
        const edges = [_]u32{ cell.up, cell.down, cell.ret };
        for (row.edges, edges) |a, b| try map.pair(a, b);
        for (std.enums.values(d.Step)) |action| {
            errdefer std.debug.print("row={} action={s}\n", .{ id, @tagName(action) });
            var run = Periodic{ .cells = machine.cells, .state = image };
            _ = try checkStep(kernel, map.image, @intCast(id), &run, action);
        }
    }
    for (kernel.entries, machine.entries, 0..) |entry, state, seed| {
        var rng = std.Random.Xoshiro256.init(seed);
        var id = entry;
        var run = Periodic{ .cells = machine.cells, .state = state };
        for (0..64) |event| {
            const action = rng.random().enumValueWithIndex(d.Step, u8);
            errdefer std.debug.print("seed={} event={} row={} action={s}\n", .{
                seed, event, id, @tagName(action),
            });
            id = try checkStep(kernel, map.image, id, &run, action);
        }
    }
}

test "§9.6 generated lowered programs agree on entry kernels and every reachable move" {
    const words = [_][]const u8{
        &.{0},
        &.{ 0, 1 },
        &.{ 1, 0, 2 },
        &.{ 7, 0, 7, 9 },
        &.{ 0, 1, 0, 1 },
    };
    const ops = [_]oracle.Action{ .stay, .inc, .dec, .clear };
    var cases: usize = 0;
    for (1..32) |cuts| {
        var blocks: [5]u8 = undefined;
        var count: usize = 0;
        var last: usize = 0;
        var grants: [6]?u8 = @splat(null);
        for (1..6) |end| {
            if ((cuts >> @intCast(end - 1)) & 1 == 0) continue;
            blocks[count] = @intCast(end - last);
            last = end;
            count += 1;
            grants[count] = ([_]?u8{ null, 0, 1, 2 })[(cuts + count) % 4];
        }
        const variant = (cuts - 1) % 15;
        const sample = cuts + (cuts - 1) / 15;
        const pair = if (variant < 1) variant else variant + 1;
        const behaviors = [_][2]oracle.Action{
            .{ .stay, .inc },
            .{ ops[pair / 4], ops[pair % 4] },
        };
        for (behaviors) |actions| {
            for ([_]u8{ 0, 0b101010, 0b111111 }) |allowed| {
                errdefer std.debug.print("cuts={b} actions={any} mask={b}\n", .{
                    cuts, actions, allowed,
                });
                try compare(.{
                    .blocks = blocks[0..count],
                    .initial = @intCast(sample % 3),
                    .grants = grants,
                    .allowed = allowed,
                    .actions = actions,
                    .word = words[sample % words.len],
                });
                cases += 1;
            }
        }
    }
    try equal(186, cases);
}
