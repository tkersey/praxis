const std = @import("std");
const tools = @import("environment.zig");
const Dir = std.Io.Dir;
const Map = std.process.Environ.Map;
const Text = []const u8;
const selection_bytes_max = 1 << 20;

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
    try tools.isolateConfig(init.environ_map);
    try init.environ_map.put("PATH", path);
    return std.process.replace(init.io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = git } },
        .argv = argv,
        .environ_map = init.environ_map,
    });
}

pub const Lease = struct {
    root: Text,

    pub fn deinit(self: Lease, io: std.Io) void {
        Dir.cwd().deleteTree(io, self.root) catch |err| {
            std.debug.print("warning: failed to clean {s}: {s}\n", .{ self.root, @errorName(err) });
        };
    }
};

pub fn prepare(init: std.process.Init, env: *Map, test_env: *Map) !Lease {
    const arena = init.arena.allocator();
    const io = init.io;
    const git = try tools.select(arena, io, env, "git");
    const tmp = env.get("TMPDIR") orelse "";
    const parent = if (tmp.len == 0 or std.mem.findScalar(u8, tmp, ':') != null) "/tmp" else tmp;
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const root = try std.fmt.allocPrint(arena, "{s}/praxis-git-{x}", .{ parent, &nonce });
    try Dir.cwd().createDir(io, root, .fromMode(0o700));
    const lease = Lease{ .root = root };
    errdefer lease.deinit(io);
    const dir = try Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);

    const path = try forwardPath(init, root, env, git.env.get("PATH").?);
    if (git.exe.len + 1 + path.len >= selection_bytes_max) return error.SelectionTooLong;
    const exe = try std.process.executablePathAlloc(io, arena);
    try Dir.cwd().copyFile(exe, dir, "git", io, .{ .permissions = .fromMode(0o700) });
    // A noexec mount must not let PATH search fall through to unisolated Git.
    try dir.access(io, "git", .{ .execute = true });
    try dir.writeFile(io, .{
        .sub_path = "selection",
        .data = try std.mem.join(arena, "\x00", &.{ git.exe, path }),
    });
    try env.put("PATH", path);
    try test_env.put("PATH", try std.mem.join(arena, ":", &.{ root, path }));
    return lease;
}

// A literal colon in the invocation directory cannot travel in PATH. Alias
// just that directory so relative entries retain their order and symlink/.. semantics.
fn forwardPath(init: std.process.Init, root: Text, env: *const Map, anchored: Text) !Text {
    const arena = init.arena.allocator();
    const cwd = try std.process.currentPathAlloc(init.io, arena);
    if (std.mem.findScalar(u8, cwd, ':') == null) return anchored;
    const raw = env.get("PATH") orelse return anchored;
    const alias = try std.fs.path.join(arena, &.{ root, "cwd" });
    var entries: std.ArrayList(Text) = .empty;
    var parts = std.mem.splitScalar(u8, raw, ':');
    var relative = false;
    while (parts.next()) |part| {
        if (!std.fs.path.isAbsolute(part)) relative = true;
        try entries.append(arena, try tools.anchored(arena, alias, part));
    }
    if (!relative) return anchored;
    try Dir.cwd().symLink(init.io, cwd, alias, .{ .is_directory = true });
    return std.mem.join(arena, ":", entries.items);
}
