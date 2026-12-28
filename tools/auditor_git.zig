const std = @import("std");
const cleanupFailed = @import("audit_process.zig").cleanupFailed;
const tools = @import("environment.zig");
const Dir = std.Io.Dir;
const Map = std.process.Environ.Map;
const Text = []const u8;
const selection_bytes_max = 1 << 20;
pub const fetch_flag = "--praxis-fetch";
const posix = std.posix;

extern "c" fn getsid(pid: posix.pid_t) posix.pid_t;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

fn detachTerminal() !void {
    const flags = posix.O{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true };
    const fd = posix.openatZ(posix.AT.FDCWD, "/dev/tty", flags, 0) catch |err| switch (err) {
        error.NoDevice, error.FileNotFound, error.PermissionDenied, error.AccessDenied => return,
        else => return err,
    };
    defer _ = posix.system.close(fd);
    const linux = std.os.linux;
    if (@import("builtin").os.tag == .linux) {
        const sid = linux.getsid(0);
        if (linux.errno(sid) != .SUCCESS or sid == linux.getpid()) return error.InvalidSession;
        if (linux.errno(linux.ioctl(fd, linux.T.IOCNOTTY, 0)) != .SUCCESS)
            return error.DetachFailed;
    } else {
        const sid = getsid(0);
        if (sid < 0 or sid == std.c.getpid()) return error.InvalidSession;
        const tiocnotty = 0x20007471;
        if (ioctl(fd, tiocnotty, @as(usize, 0)) != 0) return error.DetachFailed;
    }
}

// The pinned auditor runs some Git commands with a fresh, empty environment.
// It still searches its own PATH for git. Keep the selection next to our private
// executable so those commands use the same Git policy as fixture creation.
pub fn enter(init: std.process.Init, argv: []const Text) !void {
    if (argv.len == 0 or !std.mem.eql(u8, std.fs.path.basename(argv[0]), "git")) return;
    const arena = init.arena.allocator();
    const root = try std.process.executableDirPathAlloc(init.io, arena);
    const dir = try Dir.cwd().openDir(init.io, root, .{});
    defer dir.close(init.io);
    const saved = try dir.readFileAlloc(init.io, "selection", arena, .limited(selection_bytes_max));
    const git, const path = std.mem.cutScalar(u8, saved, 0) orelse return error.InvalidSelection;
    const fetch = argv.len > 1 and std.mem.eql(u8, argv[1], fetch_flag);
    if (fetch) try detachTerminal() else try tools.isolateConfig(init.environ_map);
    try init.environ_map.put("PATH", path);
    const args = if (fetch) try std.mem.concat(arena, Text, &.{ &.{git}, argv[2..] }) else argv;
    return std.process.replace(init.io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = git } },
        .argv = args,
        .environ_map = init.environ_map,
    });
}

pub const Lease = struct {
    root: Text,
    alias: ?Text = null,

    pub fn bin(self: Lease) Text {
        return self.alias orelse self.root;
    }

    pub fn deinit(self: Lease, io: std.Io) void {
        if (self.alias) |path|
            Dir.cwd().deleteFile(io, path) catch |err| cleanupFailed(path, err);
        Dir.cwd().deleteTree(io, self.root) catch |err| cleanupFailed(self.root, err);
    }
};

// A build already chose a runnable cache. Direct zig run uses the local
// override or Zig's global cache. Never write beside an installed binary.
fn cacheRoot(arena: std.mem.Allocator, env: *const Map, build_cache: ?Text) !Text {
    if (build_cache) |path| return path;
    const path = env.get("ZIG_LOCAL_CACHE_DIR") orelse
        try std.zig.resolveGlobalCacheDir(arena, env);
    return std.fs.path.resolve(arena, &.{path});
}

test "audit programs follow Zig cache selection independently of temporary data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var env = Map.init(alloc);
    const equal = std.testing.expectEqualStrings;
    try env.put("TMPDIR", "/data");
    try env.put("HOME", "/home/user");
    try equal("/home/user/.cache/zig", try cacheRoot(alloc, &env, null));
    try env.put("ZIG_GLOBAL_CACHE_DIR", "/global");
    try equal("/global", try cacheRoot(alloc, &env, null));
    try env.put("ZIG_LOCAL_CACHE_DIR", "/a/../local");
    try equal("/local", try cacheRoot(alloc, &env, null));
    try equal("/build:out", try cacheRoot(alloc, &env, "/build:out"));
    try equal("/a/../local", env.get("ZIG_LOCAL_CACHE_DIR").?);
}

pub fn ensureCacheDir(io: std.Io, path: Text) !void {
    var dir = try Dir.cwd().createDirPathOpen(io, path, .{});
    dir.close(io);
}

fn create(init: std.process.Init, parent: Text, name: Text) !Lease {
    const arena = init.arena.allocator();
    const io = init.io;
    const cwd = Dir.cwd();
    try ensureCacheDir(io, parent);
    const physical = try cwd.realPathFileAlloc(io, parent, arena);
    const root = try std.fs.path.join(arena, &.{ physical, name });
    try cwd.createDir(io, root, .fromMode(0o700));
    const lease = Lease{ .root = root };
    errdefer lease.deinit(io);
    const exe = try std.process.executablePathAlloc(io, arena);
    const helper = try std.fs.path.join(arena, &.{ root, "git" });
    try tools.copyPrivate(io, cwd, exe, cwd, helper, .fromMode(0o700));
    try cwd.access(io, helper, .{ .execute = true });
    return lease;
}

pub fn prepare(init: std.process.Init, env: *Map, build_cache: ?Text) !Lease {
    const arena = init.arena.allocator();
    const io = init.io;
    const git = try tools.resolve(arena, io, env, "git");
    const tmp = tools.temporaryRoot(env);
    const scratch = if (std.mem.findScalar(u8, tmp, ':') != null) "/tmp" else tmp;
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const name = try std.fmt.allocPrint(arena, "praxis-git-{x}", .{&nonce});
    const cache = cacheRoot(arena, env, build_cache) catch |err| switch (err) {
        error.AppDataDirUnavailable => scratch,
        else => return err,
    };
    // An installed runner or a compiler launcher may have no writable cache here.
    return prepareAt(init, env, git, cache, scratch, name) catch |err| {
        if (!tools.unavailable(err) or std.mem.eql(u8, cache, scratch)) return err;
        return prepareAt(init, env, git, scratch, scratch, name);
    };
}

fn prepareAt(
    init: std.process.Init,
    env: *Map,
    git: Text,
    cache: Text,
    scratch: Text,
    name: Text,
) !Lease {
    const arena = init.arena.allocator();
    const io = init.io;
    var lease = try create(init, cache, name);
    errdefer lease.deinit(io);
    // A colon-free spelling is needed only for PATH, never for execution storage.
    if (std.mem.findScalar(u8, lease.root, ':') != null) {
        const alias = try std.fs.path.join(arena, &.{ scratch, name });
        try Dir.cwd().symLink(io, lease.root, alias, .{ .is_directory = true });
        lease.alias = alias;
    }
    const dir = try Dir.cwd().openDir(io, lease.root, .{});
    defer dir.close(io);

    // Preserve symlink/.. traversal in relative search entries.
    const cwd = try std.process.currentPathAlloc(io, arena);
    const base = if (std.mem.findScalar(u8, cwd, ':') != null) blk: {
        try dir.symLink(io, cwd, "cwd", .{ .is_directory = true });
        break :blk try std.fs.path.join(arena, &.{ lease.bin(), "cwd" });
    } else cwd;
    const path = try tools.searchPath(arena, base, env);
    if (git.len + 1 + path.len >= selection_bytes_max) return error.SelectionTooLong;
    try dir.writeFile(io, .{
        .sub_path = "selection",
        .data = try std.mem.join(arena, "\x00", &.{ git, path }),
    });
    try env.put("PATH", path);
    return lease;
}
