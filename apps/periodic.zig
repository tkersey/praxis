const std = @import("std");
const publish = @import("fixture.zig").publish;
const p = @import("praxis");
const c = p.data.context.periodic;
const equal = std.testing.expectEqual;

const histories = [_]u12{ 0x001, 0x031, 0x301 };

fn compile(alloc: std.mem.Allocator, budget: u8) !c.Machine {
    const sites = [_]c.Site{ .{ .width = 4 }, .{ .width = 4 }, .{ .width = 4 }, .{ .width = 0 } };
    var limits = p.data.DerivationLimits{};
    return p.compiler.context.compilePeriodic(alloc, .{
        .sites = &sites,
        .initial = budget,
    }, &limits);
}

fn separate(alloc: std.mem.Allocator) !void {
    var stronger = try compile(alloc, 2);
    defer stronger.deinit(alloc);
    const moves = [_]c.Step{ .ret, .ret, .down, .ret, .down };
    for (histories, [_]u8{ 0, 1, 0 }) |flags, parity| {
        var run = p.run.context.Periodic{
            .cells = stronger.cells,
            .state = stronger.entries[flags],
        };
        for (moves) |move| try equal(null, try run.step(move));
        try equal(parity, (try run.step(.read)).?);
    }
}

fn edge(id: u32) !u8 {
    if (id == c.none) return 255;
    if (id >= 146) return error.InvalidEdge;
    return @intCast(id);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    try separate(init.gpa);
    var machine = try compile(init.gpa, 1);
    defer machine.deinit(init.gpa);
    try equal(146, machine.cells.len);
    const selected = machine.entries[histories[0]];
    for (histories) |flags| try equal(selected, machine.entries[flags]);

    const script = [_]c.Step{
        .down, .up, .read, .ret, .ret, .read, .up, .ret, .read, .ret, .read,
    };
    var bytes: [1 + script.len + 146 * 7]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try out.writeByte(try edge(selected));
    for (script) |move| try out.writeByte(@backingInt(move));
    for (machine.cells) |cell| {
        const s = cell.sort;
        try out.writeAll(&.{ s.site, s.remaining, s.depth, cell.read });
        try out.writeAll(&.{ try edge(cell.up), try edge(cell.down), try edge(cell.ret) });
    }
    try equal(bytes.len, out.end);
    try publish(init.io, std.Io.Dir.cwd(), args[1], &.{&bytes});
}
