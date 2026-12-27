//! The commit, index and physical input files must agree. A clean status
//! alone can conceal edits behind index flags, filters or cached results.
const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Dir = std.Io.Dir;
const Text = []const u8;
const Names = std.StringHashMapUnmanaged(void);
const Blobs = std.StringArrayHashMapUnmanaged(Text);
const process = @import("process.zig");

pub const Source = struct { commit: Text, tree: Text };

const Repo = struct {
    arena: mem.Allocator,
    io: std.Io,
    env: std.process.Environ.Map,
    git_exe: Text,
    root: Dir,
    measurement: ?Measurement,
    directories: std.StringHashMapUnmanaged(Names) = .empty,

    fn git(self: *const Repo, args: []const Text) !Text {
        const prefix = [_]Text{
            self.git_exe,
            "--no-replace-objects",
            "--no-optional-locks",
        } ++ [_]Text{
            "-c", "core.untrackedCache=false",
            "-c", "core.fsmonitor=false",
            "-c", "core.ignoreCase=false",
        };
        const argv = try mem.concat(self.arena, Text, &.{ &prefix, args });
        if (builtin.link_libc and self.measurement != null) {
            return process.run(self.arena, self.io, .{
                .argv = argv,
                .env = &self.env,
                .cwd = .{ .dir = self.root },
            }, args[0]);
        }
        const result = try std.process.run(self.arena, self.io, .{
            .argv = argv,
            .environ_map = &self.env,
            .cwd = .{ .dir = self.root },
        });
        // Git can succeed after warning that it skipped an unreadable directory.
        if (!result.term.success() or result.stderr.len != 0) {
            if (!builtin.is_test) {
                var buf: [64]u8 = undefined;
                const status = process.describe(result.term, &buf);
                std.debug.print("git {s} {s}: {s}", .{ args[0], status, result.stderr });
            }
            return error.GitFailed;
        }
        return result.stdout;
    }

    fn oid(self: *const Repo, revision: Text) !Text {
        return mem.trimEnd(u8, try self.git(&.{ "rev-parse", "--verify", revision }), "\n");
    }

    // Opening a name is insufficient on a case-insensitive volume. Even
    // .gitignore may resolve to a differently named file that ignores itself.
    fn entries(self: *Repo, path: Text) !Names {
        const parent = std.fs.path.dirname(path) orelse ".";
        const result = try self.directories.getOrPut(self.arena, parent);
        if (result.found_existing) return result.value_ptr.*;
        const dir = try self.root.openDir(self.io, parent, .{ .iterate = true });
        defer dir.close(self.io);
        const names = result.value_ptr;
        names.* = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            try names.put(self.arena, try self.arena.dupe(u8, entry.name), {});
        }
        if (!names.contains(".gitignore")) {
            _ = dir.statFile(self.io, ".gitignore", .{
                .follow_symlinks = false,
            }) catch |err| switch (err) {
                error.FileNotFound => return names.*,
                else => return err,
            };
            return error.DirtyCheckout;
        }
        return names.*;
    }
};

/// Both scans use private scratch. Only the first copies files to a fresh
/// directory, hashing the copied bytes that will actually enter the build.
pub const Measurement = struct { scratch: Text, snapshot: ?Text = null };

const Links = enum { reject, auditor_version };

pub fn verify(
    arena: mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    directory: Text,
    required: []const Text,
    measurement: ?Measurement,
) !Source {
    if (!builtin.link_libc and measurement != null) return error.MeasurementRequiresLibc;
    return verifyCheckout(arena, io, env, directory, required, measurement, .reject);
}

pub fn verifyAuditor(
    arena: mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    directory: Text,
) !Source {
    return verifyCheckout(arena, io, env, directory, &.{}, null, .auditor_version);
}

fn verifyCheckout(
    arena: mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    directory: Text,
    required: []const Text,
    measurement: ?Measurement,
    comptime links: Links,
) !Source {
    const root = try Dir.cwd().openDir(io, directory, .{});
    defer root.close(io);
    const tools = @import("environment.zig");
    var git = try tools.select(arena, io, env, "git");
    // Reading an absent tree in a partial clone can otherwise start a fetch.
    // The transport restriction also covers Git predating NO_LAZY_FETCH.
    try git.env.put("GIT_NO_LAZY_FETCH", "1");
    try git.env.put("GIT_ALLOW_PROTOCOL", "");
    if (measurement) |m| try git.env.put("TMPDIR", m.scratch);
    var repo = Repo{
        .arena = arena,
        .io = io,
        .env = git.env,
        .git_exe = git.exe,
        .root = root,
        .measurement = measurement,
    };
    const prefix = try repo.git(&.{ "rev-parse", "--is-inside-work-tree", "--show-prefix" });
    if (!mem.eql(u8, prefix, "true\n\n")) return error.NotCheckoutRoot;
    const commit = try repo.oid("HEAD^{commit}");
    const tree = try repo.oid(try mem.concat(arena, u8, &.{ commit, "^{tree}" }));

    // Ask only about untracked paths. Comparing raw bytes below needs no
    // clean filters. Explicitly ignored build directories remain opaque.
    const others = [_]Text{ "ls-files", "--others", "--exclude-standard", "-z" };
    if ((try repo.git(&others)).len != 0) return error.DirtyCheckout;
    const ignored_paths = try repo.git(&(others ++ .{ "--ignored", "--directory" }));
    var ignored = mem.tokenizeScalar(u8, ignored_paths, 0);
    while (ignored.next()) |path| _ = try repo.entries(path);

    const snapshot = if (measurement) |m| m.snapshot else null;
    const copy = if (snapshot) |dest| try Dir.cwd().openDir(io, dest, .{}) else null;
    defer if (copy) |dir| dir.close(io);
    const destination = if (copy) |dir| try dir.realPathFileAlloc(io, ".", arena) else null;
    const source = Source{ .commit = commit, .tree = tree };
    const blobs = try collectBlobs(&repo, source, copy, links);
    for (required) |path| if (!blobs.contains(path)) return error.UntrackedInput;

    const batch = 128; // Bound the argument vector even for long paths.
    var start: usize = 0;
    while (start < blobs.count()) {
        const end = @min(start + batch, blobs.count());
        var args: [3 + batch]Text = undefined;
        args[0..3].* = .{ "hash-object", "--no-filters", "--" };
        for (blobs.keys()[start..end], 3..) |path, i|
            args[i] = if (destination) |dir| try std.fs.path.join(arena, &.{ dir, path }) else path;
        var actual = mem.tokenizeScalar(u8, try repo.git(args[0 .. 3 + end - start]), '\n');
        for (blobs.values()[start..end]) |expected| {
            const hash = actual.next() orelse return error.GitFailed;
            if (!mem.eql(u8, expected, hash)) return error.BlobMismatch;
        }
        if (actual.next() != null) return error.GitFailed;
        start = end;
    }
    return source;
}

fn collectBlobs(repo: *Repo, source: Source, copy: ?Dir, comptime links: Links) !Blobs {
    const arena = repo.arena;
    const root = repo.root;
    const io = repo.io;
    const file_size_max = if (copy != null) (try std.posix.getrlimit(.FSIZE)).cur else 0;
    // Staged deletion plus intent-to-add of a tracked empty file has the
    // same stage-zero entry as the original. Check both content and intent.
    const changed = try repo.git(&.{
        "diff-index", "--cached", "--ita-invisible-in-index", "--name-only", source.commit, "--",
    });
    if (changed.len != 0) return error.IndexMismatch;
    // Only the standard -z format consistently leaves path bytes unquoted.
    var index = mem.tokenizeScalar(u8, try repo.git(&.{ "ls-files", "--stage", "-z" }), 0);
    var records = mem.tokenizeScalar(u8, try repo.git(&.{ "ls-tree", "-rzt", source.tree }), 0);
    var blobs: Blobs = .empty;
    while (records.next()) |record| {
        if (builtin.link_libc and repo.measurement != null) try process.interrupted();
        const tab = mem.findScalar(u8, record, '\t') orelse return error.GitFailed;
        const path = record[tab + 1 ..];
        const names = try repo.entries(path);
        if (!names.contains(std.fs.path.basename(path))) return error.PathMismatch;
        const stat = try root.statFile(io, path, .{ .follow_symlinks = false });
        if (mem.startsWith(u8, record, "040000 tree ")) {
            if (stat.kind != .directory) return error.PathMismatch;
            if (copy) |dir| try dir.createDir(io, path, .default_dir);
            continue;
        }
        const mode: Text = switch (stat.kind) {
            .file => if (stat.permissions.toMode() & 0o100 == 0) "100644" else "100755",
            .sym_link => if (links == .auditor_version and
                mem.eql(u8, path, "apps/seq/src/v1/VERSION"))
                "120000"
            else
                return error.PathMismatch,
            else => return error.PathMismatch,
        };
        const leaf = mem.cutPrefix(u8, record[0..tab], mode) orelse return error.PathMismatch;
        const oid = mem.cutPrefix(u8, leaf, " blob ") orelse return error.PathMismatch;
        const staged = try std.fmt.allocPrint(arena, "{s} {s} 0\t{s}", .{ mode, oid, path });
        const entry = index.next() orelse return error.IndexMismatch;
        if (!mem.eql(u8, staged, entry)) return error.IndexMismatch;
        if (stat.kind == .sym_link) {
            // hash-object follows links. Read one extra byte to reject truncated prefixes.
            const target = "../../VERSION";
            const blob = try repo.git(&.{ "cat-file", "blob", oid });
            if (!mem.eql(u8, blob, target)) return error.BlobMismatch;
            var buf: [target.len + 1]u8 = undefined;
            const n = try root.readLink(io, path, &buf);
            if (!mem.eql(u8, buf[0..n], blob)) return error.BlobMismatch;
            continue;
        }
        if (copy) |dir| {
            if (stat.size > file_size_max) return error.FileTooBig;
            try root.copyFile(path, dir, path, io, .{ .replace = false });
        }
        try blobs.put(arena, path, oid);
    }
    if (index.next() != null) return error.IndexMismatch;
    return blobs;
}
