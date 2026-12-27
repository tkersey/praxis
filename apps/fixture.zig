const std = @import("std");

/// Always-run producers share deterministic paths across build invocations.
/// A reader that has opened a fixture must keep seeing that complete version.
pub fn publish(io: std.Io, dir: std.Io.Dir, path: []const u8, parts: []const []const u8) !void {
    var output = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer output.deinit(io);
    for (parts) |part| try output.file.writeStreamingAll(io, part);
    try output.replace(io);
}

test "a second build can replace a fixture while the first is reading it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try publish(io, tmp.dir, "runtime", &.{"original"});
    const prior = try tmp.dir.openFile(io, "runtime", .{});
    defer prior.close(io);
    try publish(io, tmp.dir, "runtime", &.{ "ne", "xt" });
    const current = try tmp.dir.openFile(io, "runtime", .{});
    defer current.close(io);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings(
        "original",
        buf[0..try prior.readPositionalAll(io, &buf, 0)],
    );
    try std.testing.expectEqualStrings(
        "next",
        buf[0..try current.readPositionalAll(io, &buf, 0)],
    );
}
