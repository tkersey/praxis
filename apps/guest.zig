const std = @import("std");
const p = @import("praxis");
const publish = @import("fixture.zig").publish;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    const program = try p.check.context.CheckedProgram.issueRuntime(init.gpa, .{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .fresh = 0 },
                .{ .close = .{ .block = 1, .capture = 1 } },
                .{ .call = .{ 2, 0 } },
                .{ .read = 1 },
                .{ .xor_bits = .{ 3, 4 } },
            }, .result = 5 },
            .{ .signature = 0, .capture = .cell, .body = &.{
                .{ .read = 1 },
                .{ .request = .{ .site = 0, .payload = 2 } },
                .{ .write = .{ 1, 3 } },
            }, .result = 2 },
        },
        .operations = 1,
    }, .{}, .{
        .promise = "compare",
        .rules = "literal",
        .observations = "bit",
        .dependencies = "issue-dynamic",
    }, 4096);
    defer program.deinit();
    const runtime = program.runtime() orelse return error.MissingRuntime;
    try publish(init.io, std.Io.Dir.cwd(), args[1], &.{runtime.bytes});
}
