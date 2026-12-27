const std = @import("std");
const Map = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const Text = []const u8;

// Preserve symlink/.. traversal after the child changes working directory.
fn anchored(arena: Allocator, cwd: Text, path: Text) !Text {
    if (std.fs.path.isAbsolute(path)) return path;
    if (path.len == 0) return cwd;
    return std.fs.path.join(arena, &.{ cwd, path });
}

pub fn tools(arena: Allocator, io: std.Io, env: *const Map) !Map {
    const cwd = try std.process.currentPathAlloc(io, arena);
    var clean = Map.init(arena);
    var it = env.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.ascii.startsWithIgnoreCase(key, "GIT_")) continue;
        if (std.ascii.eqlIgnoreCase(key, "ZIG_LOCAL_CACHE_DIR") or
            std.ascii.eqlIgnoreCase(key, "ZIG_GLOBAL_CACHE_DIR") or
            std.ascii.eqlIgnoreCase(key, "ZIG_LOCAL_PKG_DIR")) continue;
        var value: Text = entry.value_ptr.*;
        if (value.len != 0 and (std.mem.eql(u8, key, "ZIG_LIB_DIR") or std.mem.eql(u8, key, "ZIG_LIBC")))
            value = try anchored(arena, cwd, value);
        try clean.put(key, value);
    }
    var paths: std.ArrayList(Text) = .empty;
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse "/usr/bin:/bin", ':');
    while (parts.next()) |part| try paths.append(arena, try anchored(arena, cwd, part));
    try clean.put("PATH", try std.mem.join(arena, ":", paths.items));
    return clean;
}

// spawn may search the parent PATH after changing to the child's cwd.
pub fn executable(arena: Allocator, io: std.Io, env: *const Map, name: Text) !Text {
    var parts = std.mem.splitScalar(u8, env.get("PATH").?, ':');
    while (parts.next()) |dir| {
        const file = try std.fs.path.join(arena, &.{ dir, name });
        std.Io.Dir.accessAbsolute(io, file, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied => continue,
            else => return err,
        };
        if ((try std.Io.Dir.cwd().statFile(io, file, .{})).kind == .file) return file;
    }
    return error.ExecutableNotFound;
}
