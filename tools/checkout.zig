//! The commit, index and physical input files must agree. A clean status
//! alone can conceal edits behind index flags, filters or cached results.
const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Dir = std.Io.Dir;
const Text = []const u8;
const Names = std.StringHashMapUnmanaged(void);
const Blobs = std.StringArrayHashMapUnmanaged(Text);
const tools = @import("environment.zig");
const listing_bytes_max = 16 << 20;
const oid_line = 64 + 1; // At most one SHA-256 object name and LF.

pub const Source = struct { commit: Text, tree: Text };

pub const Query = struct {
    argv: []const Text,
    cwd: std.process.Child.Cwd,
    env: *const std.process.Environ.Map,
    limit: usize,
};

pub const Runner = struct {
    run: *const fn (mem.Allocator, std.Io, Query, Text) anyerror!Text,
    check: ?*const fn () error{Interrupted}!void = null,
};

pub fn gitSubcommand(args: []const Text) Text {
    var rest = args;
    while (rest.len != 0) {
        const arg = rest[0];
        if (!std.mem.startsWith(u8, arg, "-")) return arg;
        const pair = std.mem.eql(u8, arg, "-C") or std.mem.eql(u8, arg, "-c");
        rest = if (pair) rest[2..] else rest[1..];
    }
    unreachable;
}

const Repo = struct {
    arena: mem.Allocator,
    io: std.Io,
    env: std.process.Environ.Map,
    git_exe: Text,
    root: Dir,
    runner: Runner,
    directories: std.StringHashMapUnmanaged(Names) = .empty,
    entries_left: usize = 1 << 19,
    name_bytes_left: usize = 16 << 20,

    fn git(self: *const Repo, args: []const Text, limit: usize) !Text {
        const prefix = [_]Text{
            self.git_exe,
            "--no-replace-objects",
            "--no-optional-locks",
        } ++ [_]Text{
            "-c", "core.untrackedCache=false",
            "-c", "core.fsmonitor=false",
            "-c", "core.ignoreCase=false",
        };
        const cmd = Query{
            .argv = try mem.concat(self.arena, Text, &.{ &prefix, args }),
            .env = &self.env,
            .cwd = .{ .dir = self.root },
            .limit = limit,
        };
        const name = gitSubcommand(args);
        return self.runner.run(self.arena, self.io, cmd, name);
    }

    fn expectEmpty(self: *const Repo, args: []const Text, comptime mismatch: anyerror) !void {
        _ = self.git(args, 0) catch |err| switch (err) {
            error.StreamTooLong => return mismatch,
            else => return err,
        };
    }

    fn oid(self: *const Repo, revision: Text) !Text {
        const line = try self.git(&.{ "rev-parse", "--verify", revision }, oid_line);
        return mem.trimEnd(u8, line, "\n");
    }

    // Command overrides can grant access and classify files, but must never
    // move the root or change the contents we are certifying.
    fn configure(self: *Repo, env: *const std.process.Environ.Map, kind: Checkout) !Repo {
        var scan = self.*;
        scan.env = try self.env.clone(self.arena);
        const commanded = env.contains("GIT_CONFIG_COUNT") or env.contains("GIT_CONFIG_PARAMETERS");
        if (commanded) {
            var it = env.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (mem.eql(u8, key, "GIT_CONFIG_PARAMETERS") or
                    mem.eql(u8, key, "GIT_CONFIG_COUNT") or
                    mem.startsWith(u8, key, "GIT_CONFIG_KEY_") or
                    mem.startsWith(u8, key, "GIT_CONFIG_VALUE_"))
                    try scan.env.put(key, entry.value_ptr.*);
            }
        }
        if (kind == .isolated) try tools.isolateConfig(&self.env);
        if (commanded or kind == .isolated) {
            // Keep repository config out of protected directory decisions.
            const records = try scan.git(&tools.directory_query, 1 << 20);
            const scratch = if (kind == .isolated) kind.isolated else null;
            try tools.directoryPolicy(self.io, &self.env, records, scratch);
        }
        if (kind == .isolated) return self.*;
        try scan.env.put("GIT_WORK_TREE", ".");
        return scan;
    }

    fn checkUntracked(self: *Repo, scan: *const Repo) !void {
        const others = [_]Text{ "ls-files", "--others", "--exclude-standard", "-z" };
        try scan.expectEmpty(&others, error.DirtyCheckout);
        const query = others ++ .{ "--ignored", "--directory" };
        const paths = try scan.git(&query, listing_bytes_max);
        var ignored = mem.tokenizeScalar(u8, paths, 0);
        while (ignored.next()) |path| _ = try self.entries(path);
    }

    // Opening a name is insufficient on a case-insensitive volume. Even
    // .gitignore may resolve to a differently named file that ignores itself.
    fn entries(self: *Repo, path: Text) !Names {
        if (self.runner.check) |check| try check();
        const parent = std.fs.path.dirname(path) orelse ".";
        const result = try self.directories.getOrPut(self.arena, parent);
        if (result.found_existing) return result.value_ptr.*;
        const dir = try self.root.openDir(self.io, parent, .{ .iterate = true });
        defer dir.close(self.io);
        const names = result.value_ptr;
        names.* = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (self.runner.check) |check| try check();
            if (self.entries_left == 0 or entry.name.len > self.name_bytes_left)
                return error.CheckoutTooLarge;
            self.entries_left -= 1;
            self.name_bytes_left -= entry.name.len;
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

pub const Checkout = union(enum) { caller, isolated: Text, measure: Measurement };

fn checkoutGit(
    arena: mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) !tools.Tool {
    var git = try tools.select(arena, io, env, "git");
    // Keep caller-selected configuration files, never repository redirects.
    const settings = [_]Text{
        "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_ATTR_NOSYSTEM",
    };
    for (settings) |key| if (env.get(key)) |value| try git.env.put(key, value);
    try tools.anchorPaths(&git.env, try std.process.currentPathAlloc(io, arena), &.{
        "HOME", "XDG_CONFIG_HOME", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM",
    });
    try tools.localReads(&git.env);
    return git;
}

pub fn verify(
    arena: mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    directory: Text,
    required: []const Text,
    runner: Runner,
    kind: Checkout,
) !Source {
    const root = try Dir.cwd().openDir(io, directory, .{});
    defer root.close(io);
    var git = try checkoutGit(arena, io, env);
    if (kind == .measure) {
        if (!builtin.link_libc) return error.MeasurementRequiresLibc;
        try git.env.put("TMPDIR", kind.measure.scratch);
    }
    var repo = Repo{
        .arena = arena,
        .io = io,
        .env = git.env,
        .git_exe = git.exe,
        .root = root,
        .runner = runner,
    };
    const scan = try repo.configure(env, kind);
    const root_query = &.{ "rev-parse", "--is-inside-work-tree", "--show-prefix" };
    const prefix = try repo.git(root_query, 4096);
    if (!mem.eql(u8, prefix, "true\n\n")) return error.NotCheckoutRoot;
    const commit = try repo.oid("HEAD^{commit}");
    const tree = try repo.oid(try mem.concat(arena, u8, &.{ commit, "^{tree}" }));

    try repo.checkUntracked(&scan);

    const snapshot = if (kind == .measure) kind.measure.snapshot else null;
    const copy = if (snapshot) |dest| try Dir.cwd().openDir(io, dest, .{}) else null;
    defer if (copy) |dir| dir.close(io);
    const destination = if (copy) |dir| try dir.realPathFileAlloc(io, ".", arena) else null;
    const source = Source{ .commit = commit, .tree = tree };
    const blobs = try collectBlobs(&repo, source, copy, kind);
    for (required) |path| if (!blobs.contains(path)) return error.UntrackedInput;

    const batch = 128; // Bound the argument vector even for long paths.
    var start: usize = 0;
    while (start < blobs.count()) {
        const end = @min(start + batch, blobs.count());
        var args: [3 + batch]Text = undefined;
        args[0..3].* = .{ "hash-object", "--no-filters", "--" };
        for (blobs.keys()[start..end], 3..) |path, i|
            args[i] = if (destination) |dir| try std.fs.path.join(arena, &.{ dir, path }) else path;
        const hashes = try repo.git(args[0 .. 3 + end - start], (end - start) * oid_line);
        var actual = mem.tokenizeScalar(u8, hashes, '\n');
        for (blobs.values()[start..end]) |expected| {
            const hash = actual.next() orelse return error.GitFailed;
            if (!mem.eql(u8, expected, hash)) return error.BlobMismatch;
        }
        if (actual.next() != null) return error.GitFailed;
        start = end;
    }
    return source;
}

fn collectBlobs(repo: *Repo, source: Source, copy: ?Dir, kind: Checkout) !Blobs {
    const arena = repo.arena;
    const root = repo.root;
    const io = repo.io;
    const file_size_max = if (copy != null) (try std.posix.getrlimit(.FSIZE)).cur else 0;
    // Staged deletion plus intent-to-add of a tracked empty file has the
    // same stage-zero entry as the original. Check both content and intent.
    try repo.expectEmpty(&.{
        "diff-index", "--cached", "--ita-invisible-in-index", "--name-only", source.commit, "--",
    }, error.IndexMismatch);
    // Only the standard -z format consistently leaves path bytes unquoted.
    const staged_files = try repo.git(&.{ "ls-files", "--stage", "-z" }, listing_bytes_max);
    const tree = try repo.git(&.{ "ls-tree", "-rzt", source.tree }, listing_bytes_max);
    var index = mem.tokenizeScalar(u8, staged_files, 0);
    var records = mem.tokenizeScalar(u8, tree, 0);
    var blobs: Blobs = .empty;
    while (records.next()) |record| {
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
            .sym_link => if (kind == .isolated and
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
            const blob = repo.git(&.{ "cat-file", "blob", oid }, target.len) catch |err|
                return if (err == error.StreamTooLong) error.BlobMismatch else err;
            if (!mem.eql(u8, blob, target)) return error.BlobMismatch;
            var buf: [target.len + 1]u8 = undefined;
            const n = try root.readLink(io, path, &buf);
            if (!mem.eql(u8, buf[0..n], blob)) return error.BlobMismatch;
            continue;
        }
        if (copy) |dir| {
            if (stat.size > file_size_max) return error.FileTooBig;
            try tools.copyPrivate(io, root, path, dir, path, stat.permissions);
        }
        try blobs.put(arena, path, oid);
    }
    if (index.next() != null) return error.IndexMismatch;
    return blobs;
}

fn unexpectedGit(_: mem.Allocator, _: std.Io, _: Query, _: Text) !Text {
    return error.UnexpectedGit;
}

test "physical name limits span directories and charge empty children only once" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const tmp_root = std.testing.environ.getPosix("TMPDIR") orelse "/tmp";
    const fixture = @import("fixture.zig");
    var tmp = try fixture.tmpDirAt(if (tmp_root.len == 0) "/tmp" else tmp_root);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/bb");
    try tmp.dir.createDirPath(io, "c/ddd");
    try tmp.dir.createDirPath(io, "e/f");

    for ([_]usize{ 2, 3 }, [_]usize{ 6, 5 }) |entries_left, name_bytes_left| {
        var repo = Repo{
            .arena = arena.allocator(),
            .io = io,
            .env = .init(arena.allocator()),
            .git_exe = "",
            .root = tmp.dir,
            .runner = .{ .run = unexpectedGit },
            .entries_left = entries_left,
            .name_bytes_left = name_bytes_left,
        };
        try std.testing.expect((try repo.entries("a/bb")).contains("bb"));
        try std.testing.expect((try repo.entries("a/other")).contains("bb"));
        try std.testing.expect((try repo.entries("c/ddd")).contains("ddd"));
        try std.testing.expectError(error.CheckoutTooLarge, repo.entries("e/f"));
    }
}
