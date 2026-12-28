const std = @import("std");
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--goals")) return issueMenus(init);
    if (args.len != 3 or args[1].len != 1 or args[1][0] < '1' or args[1][0] > '4')
        return error.InvalidReplies;
    const replies = args[1][0] - '0';
    const mode = std.meta.stringToEnum(p.amendments.Mode, args[2]) orelse return error.InvalidMode;
    var result = try p.amendments.compile(init.gpa, replies, mode, .{});
    defer result.deinit();

    var binding: [32]u8 = @splat(0);
    @memcpy(binding[0..4], "PXA1");
    binding[4] = replies;
    binding[5] = @intCast(result.machine.action_count);
    const id = try p.check.identity(result.machine, binding);
    const bytes = try p.check.encode(init.gpa, result.machine, binding);
    defer init.gpa.free(bytes);
    var entries: [256]u8 = undefined;
    for (result.classes, 0..) |class, i| entries[i] = @intCast(class);

    const out = std.Io.File.stdout();
    try out.writeStreamingAll(init.io, &id.binding);
    try out.writeStreamingAll(init.io, &id.digest);
    try out.writeStreamingAll(init.io, entries[0..result.classes.len]);
    try out.writeStreamingAll(init.io, bytes);
}

fn issueMenus(init: std.process.Init) !void {
    const out = std.Io.File.stdout();
    for (0..256) |goal| {
        const result = try p.factor.Menus(2).compile(.{ goal & 15, goal >> 4 }, &.{ 5, 9, 6, 10 });
        var states: [2]p.data.State = undefined;
        for (states[0..result.count], 0..) |*row, i| {
            row.* = .{ .sort = 0, .view = @intCast(result.rows[i]) };
        }
        const machine = p.data.Machine{
            .states = states[0..result.count],
            .edges = &.{},
            .action_count = 0,
        };
        var binding: [32]u8 = @splat(0);
        @memcpy(binding[0..4], "PXM1");
        binding[4] = @intCast(goal);
        const id = try p.check.identity(machine, binding);
        var buffer: [128]u8 = undefined;
        const image = try p.check.encodeInto(machine, binding, &buffer);
        try out.writeStreamingAll(init.io, &.{@intCast(image.len)});
        try out.writeStreamingAll(init.io, &id.binding);
        try out.writeStreamingAll(init.io, &id.digest);
        try out.writeStreamingAll(init.io, &.{
            @intCast(result.row_of[0]),
            @intCast(result.row_of[1]),
        });
        try out.writeStreamingAll(init.io, image);
    }
}
