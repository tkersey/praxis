//! A disposable checkout for the tool tests. Setup and verification see the
//! same empty home, independent of the caller's hooks, ignores and signing.
const std = @import("std");
const io = std.testing.io;
const Text = []const u8;
const Repo = @This();

arena: std.mem.Allocator,
root: Text,
cwd: Text,
dir: std.Io.Dir,
env: std.process.Environ.Map,

pub fn init(arena: std.mem.Allocator, tmp: std.Io.Dir) !Repo {
    const root = try tmp.realPathFileAlloc(io, ".", arena);
    var env = std.process.Environ.Map.init(arena);
    try env.put("PATH", std.testing.environ.getPosix("PATH") orelse return error.MissingPath);
    try env.put("HOME", root);
    try env.put("XDG_CONFIG_HOME", root);
    const dir = try tmp.createDirPathOpen(io, "work", .{});
    errdefer dir.close(io);
    const repo = Repo{
        .arena = arena,
        .root = root,
        .cwd = try dir.realPathFileAlloc(io, ".", arena),
        .dir = dir,
        .env = env,
    };
    try repo.git(&.{ "init", "--template=", "-q" });
    try repo.git(&.{ "config", "core.autocrlf", "false" });
    try repo.git(&.{ "config", "core.hooksPath", "/dev/null" });
    return repo;
}

pub fn read(repo: *const Repo, args: []const Text) !Text {
    const result = try std.process.run(repo.arena, io, .{
        .argv = try std.mem.concat(repo.arena, Text, &.{ &.{"git"}, args }),
        .cwd = .{ .dir = repo.dir },
        .environ_map = &repo.env,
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
