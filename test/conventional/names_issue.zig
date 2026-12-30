const std = @import("std");
const control = @import("names.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.ExpectedInputsAndOutputPath;
    const inputs = try std.json.parseFromSliceLeaky(control.Inputs, arena, args[1], .{});
    const policies = [_]control.Policy{ .all, .known, .diagonal };
    const pairs = try std.math.mul(usize, inputs.atoms.len, inputs.atoms.len);
    const size = try std.math.mul(usize, policies.len, pairs);
    const frames = try arena.alloc(control.Request, size);
    var n: usize = 0;
    for (policies) |policy| {
        for (inputs.atoms) |a| {
            for (inputs.atoms) |b| {
                var scope: control.Scope = .{};
                const left = try scope.bind('a', a);
                const right = try scope.bind('b', b);
                const request = control.Request{
                    .scope = scope,
                    .capture = .{ .slots = .{ left, right } },
                    .policy = policy,
                    .occurrence = inputs.occurrence,
                };
                const pending = try request.wait();
                frames[n] = try pending.checkpoint();
                n += 1;
            }
        }
    }
    const bytes = try std.json.Stringify.valueAlloc(arena, frames, .{});
    var output = try std.Io.Dir.cwd().createFileAtomic(init.io, args[2], .{ .replace = true });
    defer output.deinit(init.io);
    try output.file.writeStreamingAll(init.io, bytes);
    try output.replace(init.io);
}
