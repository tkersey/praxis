const std = @import("std");
const Map = std.process.Environ.Map;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub fn copyPrivate(
    io: std.Io,
    source: std.Io.Dir,
    path: Text,
    destination: std.Io.Dir,
    name: Text,
    permissions: std.Io.File.Permissions,
) !void {
    const in = try source.openFile(io, path, .{});
    defer in.close(io);
    const out = try destination.createFile(io, name, .{
        .permissions = permissions,
        .exclusive = true,
    });
    defer out.close(io);
    var buf: [64 * 1024]u8 = undefined;
    while (true) { // tiger: event-loop -- consume the source until EOF or an I/O error.
        const n = in.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        try out.writeStreamingAll(io, buf[0..n]);
    }
}

// A single APFS directory can have distinct real paths through /System/Volumes/Data.
pub fn identity(dir: std.Io.Dir, path: Text) ![3]u64 {
    const z = try std.posix.toPosixPath(path);
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        switch (linux.errno(linux.statx(dir.handle, &z, 0, .{ .INO = true }, &st))) {
            .SUCCESS => if (!st.mask.INO) return error.StatFailed,
            .NOENT => return error.FileNotFound,
            else => return error.StatFailed,
        }
        return .{ st.dev_major, st.dev_minor, st.ino };
    }
    var st: std.c.Stat = undefined;
    switch (std.c.errno(std.c.fstatat(dir.handle, &z, &st, 0))) {
        .SUCCESS => return .{ 0, @as(u32, @bitCast(st.dev)), st.ino },
        .NOENT => return error.FileNotFound,
        else => return error.StatFailed,
    }
}

// Preserve symlink/.. traversal after the child changes working directory.
pub fn anchored(arena: Allocator, cwd: Text, path: Text) !Text {
    if (std.fs.path.isAbsolute(path)) return path;
    if (path.len == 0) return cwd;
    return std.fs.path.join(arena, &.{ cwd, path });
}

pub const Tool = struct { exe: Text, env: Map };

pub const compiler_inputs = [_]Text{ "ZIG_LIB_DIR", "ZIG_LIBC" };
pub const caches = [_]Text{ "ZIG_LOCAL_CACHE_DIR", "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_PKG_DIR" };

pub fn localReads(env: *Map) !void {
    // The transport restriction also covers Git predating NO_LAZY_FETCH.
    try env.put("GIT_NO_LAZY_FETCH", "1");
    try env.put("GIT_ALLOW_PROTOCOL", "");
}

pub fn temporaryRoot(env: *const Map) Text {
    const tmp = env.get("TMPDIR") orelse "";
    return if (tmp.len == 0) "/tmp" else tmp;
}

pub fn unavailable(err: anyerror) bool {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => true,
        error.NotDir, error.SymLinkLoop, error.NameTooLong, error.FileNotFound => true,
        error.NoSpaceLeft, error.DiskQuota, error.NoExecutableBit => true,
        else => false,
    };
}

// Git resolves includes and quoting. Preserve its order, including empty values.
pub fn configPair(env: *Map, index: usize, key: Text, value: Text) !void {
    var buf: [64]u8 = undefined;
    try env.put(try std.fmt.bufPrint(&buf, "GIT_CONFIG_KEY_{d}", .{index}), key);
    try env.put(try std.fmt.bufPrint(&buf, "GIT_CONFIG_VALUE_{d}", .{index}), value);
}

pub fn configCount(env: *Map, count: usize) !void {
    var buf: [24]u8 = undefined;
    try env.put("GIT_CONFIG_COUNT", try std.fmt.bufPrint(&buf, "{d}", .{count}));
}

// Keep repository-local grants out of the protected settings. An extra match
// makes an empty list distinguishable from a failed configuration read.
pub const directory_query = [_]Text{
    "--git-dir=/dev/null", "-c", "praxis.probe=1", "config", "--includes",
} ++ [_]Text{
    "--show-scope", "-z", "--get-regexp", "^(safe\\.directory|praxis\\.probe)$",
};

pub const AuditorGit = struct { env: *const Map, scratch: Text, fetch_bin: ?Text = null };

pub fn configSize(env: *const Map) !usize {
    return std.fmt.parseInt(usize, env.get("GIT_CONFIG_COUNT") orelse "0", 10);
}

pub fn directoryPolicy(io: std.Io, env: *Map, records: Text, scratch: ?Text) !void {
    var settings = std.Io.Writer.Allocating.init(env.allocator);
    defer settings.deinit();
    var fields = std.mem.tokenizeScalar(u8, records, 0);
    const start = try configSize(env);
    var count = start;
    while (fields.next()) |scope| {
        const record = fields.next() orelse return error.InvalidConfig;
        // A bare key resets earlier entries just like an explicit empty value.
        const path: Text = if (std.mem.eql(u8, record, "safe.directory"))
            ""
        else
            std.mem.cutPrefix(u8, record, "safe.directory\n") orelse continue;
        const file = std.mem.eql(u8, scope, "system") or std.mem.eql(u8, scope, "global");
        if (file) {
            if (scratch != null) try directorySetting(&settings.writer, path);
            continue;
        }
        if (!std.mem.eql(u8, scope, "command")) continue;
        try configPair(env, count, "safe.directory", path);
        count += 1;
    }
    if (count != start) try configCount(env, count);
    if (settings.written().len == 0) return;
    const path = try std.fs.path.join(env.allocator, &.{ scratch.?, "directory-policy" });
    defer env.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = settings.written() });
    try env.put("GIT_CONFIG_GLOBAL", path);
}

fn directorySetting(out: *std.Io.Writer, path: Text) !void {
    try out.writeAll("[safe]\n\tdirectory = \"");
    for (path) |c| switch (c) {
        '\\', '"' => try out.writeAll(&.{ '\\', c }),
        '\n' => try out.writeAll("\\n"),
        else => try out.writeByte(c),
    };
    try out.writeAll("\"\n");
}

// A private checkout and its verification must see the same Git policy.
// Git also reads per-user ignores and attributes independently of gitconfig.
pub fn isolateConfig(env: *Map) !void {
    const keys = [_]Text{
        "GIT_CONFIG",       "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT",
        "GIT_TEMPLATE_DIR",
    };
    for (keys) |key| _ = env.swapRemove(key);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_ATTR_NOSYSTEM", "1");
    try env.put("XDG_CONFIG_HOME", "/dev/null");
}

pub fn anchorPaths(env: *Map, cwd: Text, names: []const Text) !void {
    for (names) |name| {
        const path = env.get(name) orelse continue;
        if (path.len == 0 or std.fs.path.isAbsolute(path)) continue;
        const absolute = try anchored(env.allocator, cwd, path);
        defer env.allocator.free(absolute);
        try env.put(name, absolute);
    }
}

fn executable(io: std.Io, file: Text) !bool {
    try std.Io.Dir.accessAbsolute(io, file, .{ .execute = true });
    return (try std.Io.Dir.cwd().statFile(io, file, .{})).kind == .file;
}

// Select before changing directories. Never reparse a rewritten PATH.
pub fn select(arena: Allocator, io: std.Io, env: *const Map, name: Text) !Tool {
    const cwd = try std.process.currentPathAlloc(io, arena);
    var clean = Map.init(arena);
    var it = env.iterator();
    entries: while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.ascii.startsWithIgnoreCase(key, "GIT_")) continue;
        for (caches) |cache| if (std.ascii.eqlIgnoreCase(key, cache)) continue :entries;
        try clean.put(key, entry.value_ptr.*);
    }
    try anchorPaths(&clean, cwd, &compiler_inputs);
    try clean.put("PATH", try searchPath(arena, cwd, env));
    return .{ .exe = try resolve(arena, io, env, name), .env = clean };
}

pub fn searchPath(arena: Allocator, cwd: Text, env: *const Map) !Text {
    var paths: std.ArrayList(Text) = .empty;
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse "/usr/bin:/bin", ':');
    while (parts.next()) |part| {
        const path = try anchored(arena, cwd, part);
        // Such a directory can select the tool but cannot be forwarded
        // as a single PATH entry to descendants.
        if (std.mem.findScalar(u8, path, ':') == null) try paths.append(arena, path);
    }
    if (paths.items.len == 0) return "/dev/null";
    return std.mem.join(arena, ":", paths.items);
}

// Resolve the executable against the original PATH before selecting a child
// environment. In particular, a lookup does not need to clone that environment.
pub fn resolve(arena: Allocator, io: std.Io, env: *const Map, name: Text) !Text {
    const cwd = try std.process.currentPathAlloc(io, arena);
    if (std.mem.findScalar(u8, name, '/') != null) return anchored(arena, cwd, name);
    var parts = std.mem.splitScalar(u8, env.get("PATH") orelse "/usr/bin:/bin", ':');
    while (parts.next()) |part| {
        const path = try anchored(arena, cwd, part);
        const file = try std.fs.path.join(arena, &.{ path, name });
        const usable = executable(io, file) catch |err| switch (err) {
            error.FileNotFound,
            error.NotDir,
            error.PermissionDenied,
            error.AccessDenied,
            error.SymLinkLoop,
            error.NameTooLong,
            error.BadPathName,
            error.FileBusy,
            => continue,
            else => return err,
        };
        if (usable) return file;
    }
    return error.ExecutableNotFound;
}
