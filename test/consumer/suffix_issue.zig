const std = @import("std");
const p = @import("praxis");
const equal = std.testing.expectEqual;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    var out = try std.Io.Dir.cwd().createFileAtomic(init.io, args[1], .{ .replace = true });
    defer out.deinit(init.io);
    const worlds = [_][3]u2{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 3, 0 } };
    for (worlds) |handlers| {
        for ([_]bool{ false, true }) |show| {
            var bytes: [512]u8 = undefined;
            const image = try p.compiler.compileScope(init.gpa, .{
                .handlers = handlers,
                .target = .scoped,
                .show_receiver = show,
            }, .{}, &bytes);
            const plan = try p.check.admit(init.gpa, image.bytes, image.entry.identity, .{});
            defer plan.deinit();
            const start = try p.run.enter(plan, image.entry);
            var saved: [p.run.cut_size]u8 = undefined;
            _ = try p.run.freeze(plan, start, &saved);
            var first: [8]u8 = undefined;
            for (&first, 0..) |*receipt, bits| {
                const selected = try p.run.step(plan, start, @intCast(bits & 1));
                try equal(1, selected.output);
                try equal(4, (try p.run.view(plan, selected.cut)).sort);
                const state: u16 = @intCast((bits >> 1) & 1);
                const reply = try p.run.step(plan, selected.cut, 2 + state);
                try equal(5, (try p.run.view(plan, reply.cut)).sort);
                receipt.* = @intCast(reply.output);
            }
            try out.file.writeStreamingAll(init.io, &saved);
            try out.file.writeStreamingAll(init.io, &first);
            try out.file.writeStreamingAll(init.io, image.bytes);
        }
    }
    try out.replace(init.io);
}
