const std = @import("std");
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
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
