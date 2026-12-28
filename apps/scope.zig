const std = @import("std");
const p = @import("praxis");

pub fn main(init: std.process.Init) !void {
    const out = std.Io.File.stdout();
    for (0..256) |code| {
        const source = p.language.Scope{
            .handlers = .{ @truncate(code), @truncate(code >> 2), @truncate(code >> 4) },
            .target = if (code & 64 == 0) .scoped else .outer,
            .show_receiver = code & 128 != 0,
        };
        var storage: [512]u8 = undefined;
        const image = try p.compiler.compileScope(init.gpa, source, .{}, &storage);
        var size: [2]u8 = undefined;
        std.mem.writeInt(u16, &size, @intCast(image.bytes.len), .little);
        try out.writeStreamingAll(init.io, &size);
        try out.writeStreamingAll(init.io, &image.entry.identity.binding);
        try out.writeStreamingAll(init.io, &image.entry.identity.digest);
        try out.writeStreamingAll(init.io, &.{@intCast(image.entry.class)});
        try out.writeStreamingAll(init.io, image.bytes);
    }
}
