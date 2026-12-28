const std = @import("std");
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[2].len != 1 or args[2][0] < '0' or args[2][0] > '3')
        return error.InvalidPromise;
    const promise = p.language.Promise{
        .profile = std.meta.stringToEnum(p.language.Profile, args[1]) orelse
            return error.InvalidPromise,
        .visible = @intCast(args[2][0] - '0'),
    };
    var product = try p.compiler.compile(init.gpa, p.language.Term.xor(), promise, .{});
    defer product.deinit();
    const encoder = try product.encoder();
    const bytes = try p.check.encode(init.gpa, product.quotient.machine, encoder.identity.binding);
    defer init.gpa.free(bytes);
    var entries: [64]u8 = undefined;
    for (&entries, 0..) |*entry, index| {
        const start = try encoder.entry(@intCast(index / 16), @intCast(index % 16));
        entry.* = @intCast(start.class);
    }
    const out = std.Io.File.stdout();
    try out.writeStreamingAll(init.io, &encoder.identity.binding);
    try out.writeStreamingAll(init.io, &encoder.identity.digest);
    try out.writeStreamingAll(init.io, &entries);
    try out.writeStreamingAll(init.io, bytes);
}
