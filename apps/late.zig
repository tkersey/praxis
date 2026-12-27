const std = @import("std");
const publish = @import("fixture.zig").publish;
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    const source = p.law.context.Late{ .tables = &.{ 193, 59 } };
    var budget = p.data.DerivationLimits{};
    var image = try p.compiler.context.compileLate(init.gpa, source, &budget);
    defer image.deinit();
    const plan = try p.run.context.admitLate(init.gpa, image.bytes, image.expected, .{});
    defer plan.deinit();
    var ab = p.run.context.Late.initial(plan);
    try ab.push(.a);
    try ab.push(.b);
    var ba = p.run.context.Late.initial(plan);
    try ba.push(.b);
    try ba.push(.a);

    var first: [p.run.cut_size]u8 = undefined;
    var second: [p.run.cut_size]u8 = undefined;
    try publish(
        init.io,
        std.Io.Dir.cwd(),
        args[1],
        &.{ try ab.freeze(&first), try ba.freeze(&second), image.bytes },
    );
}
