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

pub const Tool = struct { exe: Text, env: Map };

// Select before changing directories. Never reparse a rewritten PATH.
pub fn select(arena: Allocator, io: std.Io, env: *const Map, name: Text) !Tool {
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
    var exe: ?Text = null;
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse "/usr/bin:/bin", ':');
    while (parts.next()) |part| {
        const path = try anchored(arena, cwd, part);
        // Such a directory can select the tool but cannot be forwarded
        // as a single PATH entry to descendants.
        if (std.mem.findScalar(u8, path, ':') == null) try paths.append(arena, path);
        if (exe != null) continue;
        const file = try std.fs.path.join(arena, &.{ path, name });
        std.Io.Dir.accessAbsolute(io, file, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound, error.PermissionDenied, error.AccessDenied => continue,
            else => return err,
        };
        if ((try std.Io.Dir.cwd().statFile(io, file, .{})).kind == .file) exe = file;
    }
    try clean.put("PATH", if (paths.items.len == 0) "/dev/null" else try std.mem.join(arena, ":", paths.items));
    return .{ .exe = exe orelse return error.ExecutableNotFound, .env = clean };
}
