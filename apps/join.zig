const std = @import("std");
const publish = @import("fixture.zig").publish;
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 and args.len != 4) return error.ExpectedWordAndOutputPaths;
    var tables: [256]u8 = undefined;
    for (&tables, 0..) |*id, i| id.* = @intCast(i);
    var budget = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLate(init.gpa, .{ .tables = &tables }, &budget);
    defer image.deinit();
    const plan = try p.run.context.admitLate(init.gpa, image.bytes, image.expected, .{});
    defer plan.deinit();
    var chunk = p.run.context.Late.initial(plan);
    for (args[1]) |c| try chunk.push(switch (c) {
        'a' => .a,
        'b' => .b,
        else => return error.InvalidLetter,
    });
    var buf: [p.run.cut_size]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    try publish(init.io, cwd, args[2], &.{try chunk.freeze(&buf)});
    if (args.len == 4) try publish(init.io, cwd, args[3], &.{image.bytes});
}
