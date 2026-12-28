//! A disposable checkout for the tool tests. Setup retains its selected Git
//! while tests can change the caller's PATH and configuration independently.
const std = @import("std");
const io = std.testing.io;
const Text = []const u8;
const Repo = @This();
const tools = @import("environment.zig");
pub const paths = @import("test_paths");

arena: std.mem.Allocator,
root: Text,
cwd: Text,
dir: std.Io.Dir,
env: std.process.Environ.Map,
git_tool: tools.Tool,

pub fn source() !std.Io.Dir {
    return std.Io.Dir.cwd().openDir(io, paths.source, .{});
}

// std.testing.tmpDir always writes to .zig-cache in the current directory.
// Keep source reads relative to the checkout and create only under --cache-dir.
pub fn tmpDir() !std.testing.TmpDir {
    return tmpDirAt(paths.scratch);
}

pub fn tmpDirAt(parent: Text) !std.testing.TmpDir {
    var tmp: std.testing.TmpDir = undefined;
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    _ = std.base64.url_safe.Encoder.encode(&tmp.sub_path, &nonce);
    tmp.parent_dir = try std.Io.Dir.cwd().createDirPathOpen(io, parent, .{});
    errdefer tmp.parent_dir.close(io);
    try tmp.parent_dir.createDir(io, &tmp.sub_path, .fromMode(0o700));
    errdefer tmp.parent_dir.deleteDir(io, &tmp.sub_path) catch |err| {
        std.debug.print("warning: failed to remove {s}: {s}\n", .{
            &tmp.sub_path,
            @errorName(err),
        });
    };
    tmp.dir = try tmp.parent_dir.openDir(io, &tmp.sub_path, .{});
    return tmp;
}

pub fn init(arena: std.mem.Allocator, tmp: std.Io.Dir) !Repo {
    const root = try tmp.realPathFileAlloc(io, ".", arena);
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", std.testing.environ.getPosix("PATH") orelse std.Io.Threaded.default_PATH);
    try env.put("HOME", root);
    var setup = try tools.select(arena, io, &env, "git");
    try tools.isolateConfig(&setup.env);
    try tools.isolateConfig(&env);
    const dir = try tmp.createDirPathOpen(io, "work:sample", .{});
    errdefer dir.close(io);
    const repo = Repo{
        .arena = arena,
        .root = root,
        .cwd = try dir.realPathFileAlloc(io, ".", arena),
        .dir = dir,
        .env = env,
        .git_tool = setup,
    };
    try repo.git(&.{ "init", "--template=", "-q" });
    try repo.git(&.{ "config", "core.autocrlf", "false" });
    try repo.git(&.{ "config", "core.hooksPath", "/dev/null" });
    return repo;
}

pub fn read(repo: *const Repo, args: []const Text) !Text {
    const result = try std.process.run(repo.arena, io, .{
        .argv = try std.mem.concat(repo.arena, Text, &.{ &.{repo.git_tool.exe}, args }),
        .cwd = .{ .dir = repo.dir },
        .environ_map = &repo.git_tool.env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    if (!result.term.success()) {
        std.debug.print("git {s} {f}: {s}", .{ args[0], result.term, result.stderr });
        return error.FixtureFailed;
    }
    return std.mem.trimEnd(u8, result.stdout, "\n");
}

pub fn git(repo: *const Repo, args: []const Text) !void {
    _ = try repo.read(args);
}

pub fn commit(repo: *const Repo) !void {
    try repo.git(&.{
        "-c",     "user.name=Fixture",
        "-c",     "user.email=fixture@example.invalid",
        "-c",     "commit.gpgSign=false",
        "commit", "--quiet",
        "-m",     "Fixture",
    });
}
