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

pub fn prepare(init: std.process.Init, env: *Map) !Lease {
    const arena = init.arena.allocator();
    const io = init.io;
    const git = try tools.resolve(arena, io, env, "git");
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

    // A literal colon in the invocation directory cannot travel in PATH.
    // Anchor relative entries through one alias, preserving symlink/.. semantics.
    const cwd = try std.process.currentPathAlloc(io, arena);
    const base = if (std.mem.findScalar(u8, cwd, ':') != null) blk: {
        try dir.symLink(io, cwd, "cwd", .{ .is_directory = true });
        break :blk try std.fs.path.join(arena, &.{ root, "cwd" });
    } else cwd;
    const path = try tools.searchPath(arena, base, env);
    if (git.len + 1 + path.len >= selection_bytes_max) return error.SelectionTooLong;
    const exe = try std.process.executablePathAlloc(io, arena);
    try Dir.cwd().copyFile(exe, dir, "git", io, .{ .permissions = .fromMode(0o700) });
    try dir.access(io, "git", .{ .execute = true });
    try dir.writeFile(io, .{
        .sub_path = "selection",
        .data = try std.mem.join(arena, "\x00", &.{ git, path }),
    });
    try env.put("PATH", path);
    return lease;
}
