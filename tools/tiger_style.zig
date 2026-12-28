const std = @import("std");
const tools = @import("environment.zig");
const private_git = @import("auditor_git.zig");
const checkout_verifier = @import("checkout.zig");
const runner = @import("audit_process.zig");
const foreground = runner.foreground;
const AuditorGit = struct {
    env: *const std.process.Environ.Map,
    scratch: Text,
    fetch_bin: ?Text = null,
};
const Text = []const u8;
const Writer = std.Io.Writer;

pub const auditor_url = "https://github.com/tkersey/skills-zig.git";
pub const auditor_revision = "60e112f78c5de71958a288cbe4f723ca73116153";

const revision_bytes_max: usize = 256;
const output_bytes_max: usize = 16 * 1024 * 1024;
const config_bytes_max: usize = 1024 * 1024;

const git_override_vars = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",
    "GIT_SHALLOW_FILE",
    "GIT_CEILING_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_QUARANTINE_PATH",
    "GIT_ATTR_SOURCE",
};

const Options = struct {
    source: []const u8 = ".",
    build_cache: ?[]const u8 = null,
    head: []const u8 = "HEAD",
    offline: bool = false,
};

const AuditorCheckout = struct {
    path: []u8,
    temporary: bool,

    fn publish(self: *AuditorCheckout, io: std.Io, destination: []const u8) bool {
        const cwd = std.Io.Dir.cwd();
        cwd.rename(self.path, cwd, destination, io) catch |err| {
            return err == error.PathAlreadyExists or err == error.DirNotEmpty;
        };
        self.temporary = false;
        return true;
    }

    fn deinit(self: *AuditorCheckout, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.temporary) {
            std.Io.Dir.cwd().deleteTree(io, self.path) catch |err|
                runner.cleanupFailed(self.path, err);
        }
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    try private_git.enter(init, argv);
    // A blocked reader must never own the lifetime of the private checkout.
    var stderr = Writer.Allocating.init(init.gpa);
    defer stderr.deinit();
    var stdout = Writer.Allocating.init(init.gpa);
    defer stdout.deinit();
    try runner.begin(&stderr.writer);
    const result = audit(init, argv, &stdout.writer, &stderr.writer);
    const cleanup = runner.finish();
    if (cleanup == error.Interrupted) return 1;
    try std.Io.File.stderr().writeStreamingAll(init.io, stderr.written());
    try std.Io.File.stdout().writeStreamingAll(init.io, stdout.written());
    const status = try result;
    if (status == 0) try cleanup;
    return status;
}

fn audit(init: std.process.Init, argv: []const Text, stdout: *Writer, stderr: *Writer) !u8 {
    const allocator = init.gpa;
    const options = parseOptions(argv) catch |err| {
        try stderr.print(
            "invalid tiger_style arguments: {s}\n" ++
                "Usage: zig run tools/tiger_style.zig -- [audit] [--head REV] [--offline]\n",
            .{@errorName(err)},
        );
        return 64;
    };

    var git_env = try sanitizeGitEnv(allocator, init.environ_map);
    defer git_env.deinit();
    const arena = init.arena.allocator();
    try anchorEnvironment(init.io, &git_env, try std.process.currentPathAlloc(init.io, arena));
    var lease = try private_git.prepare(init, &git_env, options.build_cache);
    defer lease.deinit(init.io);

    const repo_root = try resolveRepoRoot(allocator, init.io, &git_env, stderr, options.source);
    defer allocator.free(repo_root);

    var auditor = try acquireAuditorRevision(
        allocator,
        init.io,
        .{ .env = &git_env, .scratch = lease.root, .fetch_bin = lease.bin() },
        repo_root,
        stderr,
        options.offline,
        auditor_revision,
    );
    defer auditor.deinit(allocator, init.io);

    return runAudit(init, &git_env, repo_root, auditor.path, lease, options, stdout, stderr);
}

fn runAudit(
    init: std.process.Init,
    git_env: *std.process.Environ.Map,
    repo_root: Text,
    checkout: Text,
    lease: private_git.Lease,
    options: Options,
    stdout: *Writer,
    stderr: *Writer,
) !u8 {
    const arena = init.arena.allocator();
    const main_path = try std.fs.path.join(arena, &.{ checkout, "tools/tiger_style/main.zig" });
    const auditor_main = try std.Io.Dir.cwd().realPathFileAlloc(init.io, main_path, arena);
    const compiler = resolveZigExecutable(git_env);
    const zig_exe = try tools.resolve(arena, init.io, git_env, compiler);
    if (!git_env.contains("ZIG_LOCAL_CACHE_DIR"))
        try git_env.put("ZIG_LOCAL_CACHE_DIR", lease.root);

    try stderr.print(
        "TigerStyle: head={s} auditor={s}\n",
        .{ options.head, auditor_revision },
    );
    // Acquisition is complete. Project reads may never fetch missing objects.
    try tools.localReads(git_env);
    // Both compiler invocations may use Git to select the toolchain.
    // Only the emitted test program gets the fixture environment.
    const tests = try std.fs.path.join(arena, &.{ lease.root, "tests" });
    const emit = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{tests});
    if (!try runChild(init, stdout, stderr, repo_root, git_env, &.{
        zig_exe, "test", auditor_main, "--test-no-exec", emit,
    })) return 2;
    // The fixture runner can only find the private Git entry. It restores
    // the selected helper path even if a test replaces its entire environment.
    var test_env = try privateEnvironment(arena, git_env);
    try test_env.put("PATH", lease.bin());
    if (!try runChild(init, stdout, stderr, lease.root, &test_env, &.{tests})) return 2;

    if (!try runChild(init, stdout, stderr, repo_root, git_env, &.{
        zig_exe,        "run",    auditor_main, "--",
        "audit-commit", "--head", options.head, "--forbid-global-capabilities",
    })) return 2;
    return 0;
}

fn parseOptions(argv: []const []const u8) !Options {
    var options: Options = .{};
    var saw_head = false;
    var index: usize = 1;
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--build")) {
        if (argv.len < 4) return error.MissingPath;
        options.source = argv[2];
        options.build_cache = argv[3];
        index = 4;
    }
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "audit") or std.mem.eql(u8, arg, "--all")) {
            continue;
        } else if (std.mem.eql(u8, arg, "--offline")) {
            options.offline = true;
        } else if (std.mem.eql(u8, arg, "--head")) {
            index += 1;
            if (index >= argv.len or saw_head) return error.InvalidHead;
            options.head = argv[index];
            saw_head = true;
        } else if (arg.len > 0 and arg[0] != '-' and !saw_head) {
            options.head = arg;
            saw_head = true;
        } else {
            return error.UnknownArgument;
        }
    }
    if (!revisionValid(options.head)) return error.InvalidHead;
    return options;
}

fn revisionValid(revision: []const u8) bool {
    if (revision.len == 0 or revision.len > revision_bytes_max) return false;
    if (revision[0] == '-') return false;
    for (revision) |byte| {
        if (std.ascii.isControl(byte) or std.ascii.isWhitespace(byte)) return false;
    }
    return true;
}

fn resolveZigExecutable(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("TIGER_STYLE_ZIG_EXE")) |exe| if (exe.len > 0) return exe;
    if (env.get("PROTEAN_ZIG_EXE")) |exe| if (exe.len > 0) return exe;
    return "zig";
}

fn anchorEnvironment(io: std.Io, env: *std.process.Environ.Map, cwd: []const u8) !void {
    try tools.anchorPaths(env, cwd, &tools.compiler_inputs);
    try tools.anchorPaths(env, cwd, &tools.caches);
    try tools.anchorPaths(env, cwd, &.{
        "HOME",       "TMPDIR",            "XDG_CACHE_HOME",    "XDG_CONFIG_HOME",
        "GIT_CONFIG", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_GLOBAL",
    });
    // Zig normalizes cache paths lexically. Bind the physical scratch parent
    // before deriving any owned paths, leaving caller-owned caches untouched.
    const tmp = env.get("TMPDIR") orelse return;
    if (tmp.len == 0) return;
    const physical = std.Io.Dir.cwd().realPathFileAlloc(io, tmp, env.allocator) catch |err| {
        if (!tools.unavailable(err)) return err;
        _ = env.swapRemove("TMPDIR");
        return;
    };
    defer env.allocator.free(physical);
    try env.put("TMPDIR", physical);
}

fn sanitizeGitEnv(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var sanitized = try environment.clone(allocator);
    errdefer sanitized.deinit();
    for (git_override_vars) |key| _ = sanitized.swapRemove(key);
    try sanitized.put("GIT_NO_REPLACE_OBJECTS", "1");
    try sanitized.put("GIT_OPTIONAL_LOCKS", "0");
    return sanitized;
}

fn resolveRepoRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    source: []const u8,
) ![]u8 {
    const args = &.{ "-C", source, "rev-parse", "--show-toplevel" };
    const out = try runCapture(allocator, io, env, writer, args, 4096);
    defer allocator.free(out);
    return allocator.dupe(u8, try worktreeRoot(out));
}

fn worktreeRoot(out: Text) !Text {
    const root = std.mem.cutSuffix(u8, out, "\n") orelse return error.InvalidRoot;
    if (!std.fs.path.isAbsolute(root)) return error.InvalidRoot;
    return root;
}

fn transportRoot(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: *Writer,
    source: Text,
) !Text {
    const args = &.{ "-C", source, "rev-parse", "--show-toplevel" };
    var query = try env.clone(arena);
    try query.put("LC_ALL", "C");
    const result = try gitResult(arena, io, &query, args, 4096, config_bytes_max);
    if (result.term.success()) return worktreeRoot(result.stdout);
    if (result.term == .exited and result.term.exited == 128 and result.stdout.len == 0) {
        var lines = std.mem.tokenizeScalar(u8, result.stderr, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "fatal: not a git repository (or any ") or
                std.mem.eql(u8, line, "fatal: this operation must be run in a work tree"))
                return source;
        }
    }
    try gitFailure(writer, "rev-parse", result);
    return error.CommandFailed;
}

fn acquireAuditorRevision(
    allocator: std.mem.Allocator,
    io: std.Io,
    git: AuditorGit,
    repo_root: []const u8,
    writer: anytype,
    offline: bool,
    expected_revision: []const u8,
) !AuditorCheckout {
    const mirror = git.env.get("TIGER_STYLE_AUDITOR_DIR") orelse "";
    const local = mirror.len != 0;
    const cache_path = if (local)
        null
    else
        try resolveCachePath(allocator, git.env, expected_revision);
    defer if (cache_path) |p| allocator.free(p);

    var publish = cache_path;
    if (cache_path) |cached| {
        if (verifyPinned(allocator, io, git, cached, expected_revision)) {
            return .{ .path = try allocator.dupe(u8, cached), .temporary = false };
        } else |err| if (err != error.AuditorCacheMissing) {
            try rejectCache(writer, cached, err);
            if (offline) return err;
            publish = null;
        }
    }

    if (!local and offline) {
        try writer.print(
            "TigerStyle offline mode requires cached auditor {s} or TIGER_STYLE_AUDITOR_DIR.\n",
            .{expected_revision},
        );
        return error.OfflineAuditorCacheMissing;
    }

    // A relative mirror names a directory at invocation, never in the stage.
    const resolved = if (local)
        try std.Io.Dir.cwd().realPathFileAlloc(io, mirror, allocator)
    else
        null;
    defer if (resolved) |path| allocator.free(path);
    return exportVerifiedCheckout(
        allocator,
        io,
        git,
        repo_root,
        writer,
        resolved orelse auditor_url,
        expected_revision,
        publish,
    );
}

fn rejectCache(writer: *Writer, path: Text, err: anyerror) !void {
    try writer.print("TigerStyle rejected cache {s}: {s}\n", .{ path, @errorName(err) });
    switch (err) {
        error.AuditorCacheMissing,
        error.CacheUnavailable,
        error.AuditorCacheCorrupted,
        error.AuditorRevisionMismatch,
        error.NotCheckoutRoot,
        error.DirtyCheckout,
        error.BlobMismatch,
        error.IndexMismatch,
        error.PathMismatch,
        => {},
        else => return err,
    }
}

fn resolveCachePath(
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    expected_revision: []const u8,
) !?[]u8 {
    if (env.get("TIGER_STYLE_CACHE_DIR")) |root| {
        if (root.len > 0) {
            return try std.fs.path.join(allocator, &.{ root, expected_revision });
        }
    }
    if (env.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) {
            return try std.fs.path.join(
                allocator,
                &.{ xdg, "tiger-style", "auditor", expected_revision },
            );
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            return try std.fs.path.join(
                allocator,
                &.{ home, ".cache", "tiger-style", "auditor", expected_revision },
            );
        }
    }
    return null;
}

fn privateEnvironment(
    allocator: std.mem.Allocator,
    caller: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var private = try caller.clone(allocator);
    errdefer private.deinit();
    try tools.isolateConfig(&private);
    return private;
}

fn buildFetchEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_env: *const std.process.Environ.Map,
    stage: *const std.process.Environ.Map,
    repo_root: []const u8,
    writer: *Writer,
    local: bool,
) !std.process.Environ.Map {
    const config_source = git_env.get("PROTEAN_QUALIFICATION_GIT_SOURCE") orelse repo_root;
    var query = try git_env.clone(allocator);
    defer query.deinit();
    // GIT_CONFIG acts as --file for git config alone. Read the settings
    // that a fetch in the selected project would actually consult.
    _ = query.swapRemove("GIT_CONFIG");
    // Guarantee a match so stderr tracing and a failed query are unambiguous.
    const transport_pattern = if (local)
        "^(protocol(\\.file)?\\.allow|praxis\\.transportprobe)$"
    else
        "^(url|http|https|credential|protocol|transfer|ssh)\\." ++
            "|^core\\.(sshcommand|gitproxy)$|^praxis\\.transportprobe$";
    const records = captureGit(allocator, io, &query, writer, &.{
        "-C",              config_source, "-c", "praxis.transportprobe=1",
        "config",          "--includes",  "-z", "--get-regexp",
        transport_pattern,
    }, config_bytes_max, 64 * 1024) catch |err| switch (err) {
        error.CommandFailed => return error.GitConfigFailed,
        else => return err,
    };
    defer allocator.free(records);

    var env = try stage.clone(allocator);
    errdefer env.deinit();
    try env.put("GIT_TERMINAL_PROMPT", "0");
    try env.put("GIT_ASKPASS", "");
    try env.put("SSH_ASKPASS", "");
    try env.put("SSH_ASKPASS_REQUIRE", "never");
    try env.put("GCM_INTERACTIVE", "0");
    // Helpers run only during fetch and need their caller-relative settings.
    if (!local) {
        if (git_env.get("XDG_CONFIG_HOME")) |xdg| {
            try env.put("XDG_CONFIG_HOME", xdg);
        } else {
            _ = env.swapRemove("XDG_CONFIG_HOME");
        }
    }
    var count = try tools.configSize(&env);
    var entries = std.mem.tokenizeScalar(u8, records, 0);
    while (entries.next()) |record| {
        const newline = std.mem.indexOfScalar(u8, record, '\n');
        const key = if (newline) |nl| record[0..nl] else record;
        if (std.mem.eql(u8, key, "praxis.transportprobe")) continue;
        const val = if (newline) |nl| record[nl + 1 ..] else "true";
        try tools.configPair(&env, count, key, val);
        count += 1;
    }
    try tools.configCount(&env, count);
    return env;
}

fn cacheError(err: anyerror, missing: anyerror) anyerror {
    return switch (err) {
        error.FileNotFound, error.NotDir => missing,
        else => if (tools.unavailable(err)) error.CacheUnavailable else err,
    };
}

fn verifyPinned(
    allocator: std.mem.Allocator,
    io: std.Io,
    caller: AuditorGit,
    path: []const u8,
    expected_revision: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err|
        return cacheError(err, error.AuditorCacheMissing);
    if (stat.kind != .directory) return error.AuditorCacheCorrupted;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Do not let a missing cache checkout select a repository above it.
    const git = try std.fs.path.join(arena.allocator(), &.{ path, ".git" });
    const metadata = cwd.statFile(io, git, .{ .follow_symlinks = false }) catch |err|
        return cacheError(err, error.AuditorCacheCorrupted);
    if (metadata.kind != .directory and metadata.kind != .file)
        return error.AuditorCacheCorrupted;
    const source = try checkout_verifier.verify(
        arena.allocator(),
        io,
        caller.env,
        path,
        &.{},
        runner.verifier,
        .{ .isolated = caller.scratch },
    );
    if (!std.mem.eql(u8, source.commit, expected_revision)) return error.AuditorRevisionMismatch;
}

fn createStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent: []const u8,
    cache: bool,
) !AuditorCheckout {
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const name = "{s}/tiger-style-auditor-{x}";
    const path = try std.fmt.allocPrint(allocator, name, .{ parent, nonce });
    errdefer allocator.free(path);
    if (cache) try private_git.ensureCacheDir(io, parent);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, path, if (cache) .default_dir else .fromMode(0o700));
    errdefer cwd.deleteTree(io, path) catch |err| runner.cleanupFailed(path, err);
    if (cache) try checkVolume(io, path);
    return .{ .path = path, .temporary = true };
}

// Probe the fresh storage before fetching. A cache that cannot distinguish
// executables would reject valid source or require a weaker verification.
fn checkVolume(io: std.Io, path: Text) !void {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    for ([_]u16{ 0o600, 0o700 }) |mode| {
        const file = try dir.createFile(io, "mode", .{
            .permissions = .fromMode(mode),
            .exclusive = true,
        });
        const stat = file.stat(io);
        file.close(io);
        try dir.deleteFile(io, "mode");
        if ((try stat).permissions.toMode() & 0o100 != mode & 0o100)
            return error.NoExecutableBit;
    }
}

fn exportVerifiedCheckout(
    allocator: std.mem.Allocator,
    io: std.Io,
    caller: AuditorGit,
    project: []const u8,
    writer: anytype,
    source: []const u8,
    revision: []const u8,
    cache: ?[]const u8,
) !AuditorCheckout {
    const scratch = tools.temporaryRoot(caller.env);
    const parent = if (cache) |dest| std.fs.path.dirname(dest) orelse scratch else scratch;
    var publish = cache;
    var stage = createStage(allocator, io, parent, cache != null) catch |err| fallback: {
        if (cache == null or !tools.unavailable(err)) return err;
        publish = null;
        break :fallback try createStage(allocator, io, scratch, false);
    };
    errdefer stage.deinit(allocator, io);
    try populateAuditorStage(allocator, io, caller, writer, .{
        .project = project,
        .stage = stage.path,
        .source = source,
        .revision = revision,
    });

    const dest = publish orelse return stage;
    if (!stage.publish(io, dest)) return stage;
    // Another process may have published its own checkout first.
    verifyPinned(allocator, io, caller, dest, revision) catch |err| {
        try rejectCache(writer, dest, err);
        if (!stage.temporary) return err;
        return stage;
    };
    const owned = try allocator.dupe(u8, dest);
    stage.deinit(allocator, io);
    return .{ .path = owned, .temporary = false };
}

// Git versions differ on the default file policy. Ask the selected Git in
// the empty stage, without URL rewrites or contact with the mirror. Only
// then narrow the real fetch and its descendants to local files.
fn restrictToMirror(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    writer: anytype,
    stage: []const u8,
) !void {
    if (env.get("GIT_ALLOW_PROTOCOL")) |allowed| {
        var protocols = std.mem.splitScalar(u8, allowed, ':');
        while (protocols.next()) |protocol| {
            if (std.mem.eql(u8, protocol, "file")) break;
        } else return error.FileTransportDenied;
    } else {
        const refs = try runCapture(allocator, io, env, writer, &.{
            "-C", stage, "ls-remote", ".",
        }, 4096);
        allocator.free(refs);
    }
    try env.put("GIT_ALLOW_PROTOCOL", "file");
}

fn stageEnvironment(
    allocator: std.mem.Allocator,
    io: std.Io,
    caller: AuditorGit,
    writer: *Writer,
) !std.process.Environ.Map {
    var stage = try caller.env.clone(allocator);
    errdefer stage.deinit();
    _ = stage.swapRemove("GIT_CONFIG");
    const get = runCapture;
    const keys = try get(allocator, io, &stage, writer, &tools.directory_query, config_bytes_max);
    defer allocator.free(keys);
    try tools.isolateConfig(&stage);
    try tools.directoryPolicy(io, &stage, keys, caller.scratch);
    return stage;
}

const Transfer = struct { project: Text, stage: Text, source: Text, revision: Text };

fn populateAuditorStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    caller: AuditorGit,
    writer: *Writer,
    transfer: Transfer,
) !void {
    var private = try stageEnvironment(allocator, io, caller, writer);
    defer private.deinit();
    const init_out = try runCapture(allocator, io, &private, writer, &.{
        "init", "--quiet", "--object-format=sha1", "--template=", transfer.stage,
    }, 4096);
    allocator.free(init_out);

    try fetchRevision(allocator, io, caller, &private, writer, transfer);

    const checkout_out = try runCapture(allocator, io, &private, writer, &.{
        "-C",
        transfer.stage,
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "advice.detachedHead=false",
        "checkout",
        "--quiet",
        "--detach",
        "FETCH_HEAD",
    }, 4096);
    allocator.free(checkout_out);

    try verifyPinned(allocator, io, caller, transfer.stage, transfer.revision);
}

fn fetchRevision(
    allocator: std.mem.Allocator,
    io: std.Io,
    caller: AuditorGit,
    stage: *const std.process.Environ.Map,
    writer: *Writer,
    transfer: Transfer,
) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const local = std.fs.path.isAbsolute(transfer.source);
    const env = caller.env;
    var fetch = try buildFetchEnv(arena, io, env, stage, transfer.project, writer, local);

    const selected = env.get("PROTEAN_QUALIFICATION_GIT_SOURCE");
    const root = if (selected) |dir|
        try transportRoot(arena, io, env, writer, dir)
    else
        transfer.project;
    if (local) try restrictToMirror(arena, io, &fetch, writer, transfer.stage);
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, transfer.stage, arena);
    const args = [_]Text{
        private_git.fetch_flag,
        "-C",
        root,
        try std.fmt.allocPrint(arena, "--git-dir={s}/.git", .{absolute}),
        try std.fmt.allocPrint(arena, "--work-tree={s}", .{absolute}),
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "credential.interactive=false",
        "fetch",
        "--quiet",
        "--no-tags",
        "--depth=1",
        transfer.source,
        transfer.revision,
    };
    if (caller.fetch_bin) |bin| try fetch.put("PATH", bin);
    const command = if (caller.fetch_bin != null) &args else args[1..];
    _ = runCapture(arena, io, &fetch, writer, command, 4096) catch |err| {
        if (!local and err == error.CommandFailed) try writer.writeAll(
            "TigerStyle fetch runs unattended. If authentication is needed, fetch with Git " ++
                "separately and set TIGER_STYLE_AUDITOR_DIR to the local checkout.\n",
        );
        return err;
    };
}

fn gitResult(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    args: []const []const u8,
    stdout_limit: usize,
    stderr_limit: usize,
) !std.process.RunResult {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const git = try tools.resolve(arena, io, env, "git");
    return foreground(allocator, io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &.{git}, args }),
        .cwd = .inherit,
        .env = env,
        .limit = stdout_limit,
    }, stderr_limit);
}

fn gitFailure(writer: *Writer, name: Text, result: std.process.RunResult) !void {
    var buf: [64]u8 = undefined;
    const status = runner.describe(result.term, &buf);
    const message = std.mem.trim(u8, result.stderr, " \t\r\n");
    try writer.print("command failed: git {s} {s} stderr={s}\n", .{ name, status, message });
}

fn captureGit(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: *Writer,
    args: []const []const u8,
    stdout_limit: usize,
    stderr_limit: usize,
) ![]u8 {
    const result = try gitResult(allocator, io, env, args, stdout_limit, stderr_limit);
    defer allocator.free(result.stderr);
    if (result.term.success()) return result.stdout;
    defer allocator.free(result.stdout);
    try gitFailure(writer, checkout_verifier.gitSubcommand(args), result);
    return error.CommandFailed;
}

fn runCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: *Writer,
    args: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    return captureGit(allocator, io, env, writer, args, stdout_limit, 1024 * 1024);
}

fn runChild(
    init: std.process.Init,
    stdout: *Writer,
    stderr: *Writer,
    cwd_path: []const u8,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !bool {
    const allocator = init.gpa;
    const result = foreground(allocator, init.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .env = env,
        .limit = output_bytes_max,
    }, output_bytes_max) catch |err| switch (err) {
        error.StreamTooLong, error.IncompleteCommandOutput => {
            try stderr.print("error: {s}\n", .{@errorName(err)});
            return false;
        },
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try stdout.writeAll(result.stdout);
    try stderr.writeAll(result.stderr);
    if (result.term.success()) return true;
    var buf: [64]u8 = undefined;
    const status = runner.describe(result.term, &buf);
    try stderr.print("command failed: {s} {s}\n", .{ argv[0], status });
    return false;
}

test {
    _ = private_git;
}

test "parseOptions accepts audit, head, and offline flags" {
    const defaults = try parseOptions(&.{"tiger_style"});
    try std.testing.expectEqualStrings("HEAD", defaults.head);
    try std.testing.expect(!defaults.offline);

    const explicit = try parseOptions(&.{
        "tiger_style", "audit", "--head", "abc123", "--offline",
    });
    try std.testing.expectEqualStrings("abc123", explicit.head);
    try std.testing.expect(explicit.offline);

    const positional = try parseOptions(&.{ "tiger_style", "--all", "HEAD" });
    try std.testing.expectEqualStrings("HEAD", positional.head);

    const build = try parseOptions(&.{
        "tiger_style", "--build", "src tree", "out:cache", "audit", "--head", "HEAD", "--offline",
    });
    try std.testing.expectEqualStrings("src tree", build.source);
    try std.testing.expectEqualStrings("out:cache", build.build_cache.?);
    try std.testing.expect(build.offline);
    try std.testing.expectError(
        error.MissingPath,
        parseOptions(&.{ "tiger_style", "--build", "src" }),
    );

    try std.testing.expectError(
        error.InvalidHead,
        parseOptions(&.{ "tiger_style", "--head", "--bad" }),
    );
    try std.testing.expectError(
        error.UnknownArgument,
        parseOptions(&.{ "tiger_style", "--unknown" }),
    );
}

test "sanitizeGitEnv strips override variables and disables replace objects" {
    var raw = std.process.Environ.Map.init(std.testing.allocator);
    defer raw.deinit();
    try raw.put("GIT_DIR", "/tmp/other");
    try raw.put("GIT_WORK_TREE", "/tmp/work");
    try raw.put("PATH", "/usr/bin");

    var sanitized = try sanitizeGitEnv(std.testing.allocator, &raw);
    defer sanitized.deinit();
    try std.testing.expect(sanitized.get("GIT_DIR") == null);
    try std.testing.expect(sanitized.get("GIT_WORK_TREE") == null);
    try std.testing.expectEqualStrings("1", sanitized.get("GIT_NO_REPLACE_OBJECTS").?);
    try std.testing.expectEqualStrings("0", sanitized.get("GIT_OPTIONAL_LOCKS").?);
    try std.testing.expectEqualStrings("/usr/bin", sanitized.get("PATH").?);
}

test "compiler paths keep their caller context and only private Git work drops config" {
    const alloc = std.testing.allocator;
    var caller = std.process.Environ.Map.init(alloc);
    defer caller.deinit();
    try caller.put("ZIG_LIB_DIR", "link/../lib");
    try caller.put("ZIG_LIBC", "libc.txt");
    try caller.put("ZIG_LOCAL_CACHE_DIR", "../cache");
    try caller.put("ZIG_GLOBAL_CACHE_DIR", "/shared");
    try caller.put("GIT_CONFIG_GLOBAL", "config");
    try caller.put("GIT_CONFIG_COUNT", "1");
    try caller.put("GIT_CONFIG_KEY_0", "core.bigFileThreshold");
    try caller.put("GIT_CONFIG_VALUE_0", "1");
    try anchorEnvironment(std.testing.io, &caller, "/work");
    var private = try privateEnvironment(alloc, &caller);
    defer private.deinit();

    const equal = std.testing.expectEqualStrings;
    for ([_]*const std.process.Environ.Map{ &caller, &private }) |env| {
        try equal("/work/link/../lib", env.get("ZIG_LIB_DIR").?);
        try equal("/work/libc.txt", env.get("ZIG_LIBC").?);
        try equal("/work/../cache", env.get("ZIG_LOCAL_CACHE_DIR").?);
        try equal("/shared", env.get("ZIG_GLOBAL_CACHE_DIR").?);
    }
    try equal("/work/config", caller.get("GIT_CONFIG_GLOBAL").?);
    try equal("1", caller.get("GIT_CONFIG_COUNT").?);
    try equal("/dev/null", private.get("GIT_CONFIG_GLOBAL").?);
    try std.testing.expect(private.get("GIT_CONFIG_COUNT") == null);
}

fn testScratch() !std.testing.TmpDir {
    const tmp = std.testing.environ.getPosix("TMPDIR") orelse "/tmp";
    return @import("fixture.zig").tmpDirAt(if (tmp.len == 0) "/tmp" else tmp);
}

test "Zig and filesystem cleanup agree on scratch through a symlink and parent" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try testScratch();
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "point/child");
    try tmp.dir.symLink(io, "point/child", "alias", .{ .is_directory = true });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cwd);
    const expected = try tmp.dir.realPathFileAlloc(io, "point", alloc);
    defer alloc.free(expected);
    const absolute = try std.fs.path.join(alloc, &.{ cwd, "alias/../" });
    defer alloc.free(absolute);

    const cache = try std.fs.path.join(alloc, &.{ cwd, "alias" });
    defer alloc.free(cache);
    var stage = try createStage(alloc, io, cache, true);
    defer stage.deinit(alloc, io);
    const child = std.fs.path.basename(stage.path);
    const target = try std.fs.path.join(alloc, &.{ "point", "child", child });
    defer alloc.free(target);
    try tmp.dir.access(io, target, .{});

    for ([_][]const u8{ "alias/..", absolute }) |path| {
        var env = std.process.Environ.Map.init(alloc);
        defer env.deinit();
        try env.put("TMPDIR", path);
        try anchorEnvironment(io, &env, cwd);
        const parent = env.get("TMPDIR").?;
        const lexical = try std.fs.path.resolve(alloc, &.{parent});
        defer alloc.free(lexical);
        try std.testing.expectEqualStrings(expected, lexical);
        try std.testing.expectEqualStrings(expected, parent);
    }
}

test "offline acquisition fails closed when cache is missing and exports local mirrors" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    const empty_cache = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "cache" });
    defer std.testing.allocator.free(empty_cache);

    var raw = std.process.Environ.Map.init(std.testing.allocator);
    defer raw.deinit();
    try raw.put("TIGER_STYLE_CACHE_DIR", empty_cache);
    var git_env = try sanitizeGitEnv(std.testing.allocator, &raw);
    defer git_env.deinit();

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectError(
        error.OfflineAuditorCacheMissing,
        acquireAuditorRevision(
            std.testing.allocator,
            std.testing.io,
            .{ .env = &git_env, .scratch = tmp_path },
            ".",
            &output.writer,
            true,
            auditor_revision,
        ),
    );
}

fn testRunGit(
    env: *const std.process.Environ.Map,
    out: anytype,
    argv: []const []const u8,
) !void {
    const res = try runCapture(std.testing.allocator, std.testing.io, env, out, argv, 4096);
    std.testing.allocator.free(res);
}

fn testSetupMirror(
    tmp: *std.testing.TmpDir,
    tmp_path: []const u8,
    sub_name: []const u8,
    env: *std.process.Environ.Map,
    out: anytype,
) !struct { mirror: []u8, sha: []u8 } {
    try tools.isolateConfig(env);
    if (std.testing.environ.getPosix("PATH")) |path| try env.put("PATH", path);
    const mirror = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, sub_name });
    errdefer std.testing.allocator.free(mirror);
    try tmp.dir.createDir(std.testing.io, sub_name, .default_dir);
    try testRunGit(env, out, &.{ "-C", mirror, "init", "--quiet", "--template=" });
    try testRunGit(env, out, &.{ "-C", mirror, "config", "user.name", "Test" });
    try testRunGit(env, out, &.{ "-C", mirror, "config", "user.email", "t@e.c" });
    const file_rel = try std.fmt.allocPrint(std.testing.allocator, "{s}/a.zig", .{sub_name});
    defer std.testing.allocator.free(file_rel);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = file_rel,
        .data = "pub fn x() void {}\n",
    });
    try testRunGit(env, out, &.{ "-C", mirror, "add", "a.zig" });
    try testRunGit(env, out, &.{ "-C", mirror, "commit", "--quiet", "-m", "init" });
    const sha_raw = try runCapture(
        std.testing.allocator,
        std.testing.io,
        env,
        out,
        &.{ "-C", mirror, "rev-parse", "HEAD" },
        revision_bytes_max,
    );
    defer std.testing.allocator.free(sha_raw);
    const sha = try std.testing.allocator.dupe(u8, std.mem.trim(u8, sha_raw, " \t\r\n"));
    return .{ .mirror = mirror, .sha = sha };
}

test "fetch configuration defaults to the selected checkout and honors an explicit source" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try testScratch();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    const repo = try testSetupMirror(&tmp, root, "selected ", &env, &out.writer);
    defer alloc.free(repo.mirror);
    defer alloc.free(repo.sha);
    const selected = try resolveRepoRoot(alloc, io, &env, &out.writer, repo.mirror);
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(repo.mirror, selected);
    _ = env.swapRemove("XDG_CONFIG_HOME");
    try env.put("GIT_TRACE", "1");
    const git = AuditorGit{ .env = &env, .scratch = root };
    var stage = try stageEnvironment(alloc, io, git, &out.writer);
    defer stage.deinit();
    var empty = try buildFetchEnv(alloc, io, &env, &stage, selected, &out.writer, false);
    defer empty.deinit();
    try std.testing.expectEqualStrings("0", empty.get("GIT_CONFIG_COUNT").?);
    try std.testing.expect(empty.get("XDG_CONFIG_HOME") == null);
    try testRunGit(&env, &out.writer, &.{
        "-C", selected, "config", "protocol.file.allow", "always",
    });
    try env.put("GIT_CONFIG", "/dev/null");
    try env.put("XDG_CONFIG_HOME", "helpers");
    try anchorEnvironment(io, &env, root);
    var fetch = try buildFetchEnv(alloc, io, &env, &stage, selected, &out.writer, false);
    defer fetch.deinit();
    const helpers = try std.fs.path.join(alloc, &.{ root, "helpers" });
    defer alloc.free(helpers);
    try std.testing.expectEqualStrings(helpers, fetch.get("XDG_CONFIG_HOME").?);
    try std.testing.expect(fetch.get("GIT_CONFIG") == null);
    try std.testing.expectEqualStrings("1", fetch.get("GIT_CONFIG_COUNT").?);
    try std.testing.expectEqualStrings("protocol.file.allow", fetch.get("GIT_CONFIG_KEY_0").?);
    try std.testing.expectEqualStrings("always", fetch.get("GIT_CONFIG_VALUE_0").?);
    try env.put("PROTEAN_QUALIFICATION_GIT_SOURCE", selected);
    try tools.configPair(&env, 0, "safe.directory", selected);
    try tools.configCount(&env, 1);
    var shared = try stageEnvironment(alloc, io, git, &out.writer);
    defer shared.deinit();
    const equal = std.testing.expectEqualStrings;
    try equal("1", shared.get("GIT_CONFIG_COUNT").?);
    try equal("safe.directory", shared.get("GIT_CONFIG_KEY_0").?);
    try equal(selected, shared.get("GIT_CONFIG_VALUE_0").?);
    var explicit = try buildFetchEnv(alloc, io, &env, &shared, "/absent", &out.writer, false);
    defer explicit.deinit();
    try equal("2", explicit.get("GIT_CONFIG_COUNT").?);
    try equal("safe.directory", explicit.get("GIT_CONFIG_KEY_0").?);
    try equal(selected, explicit.get("GIT_CONFIG_VALUE_0").?);
    try equal("protocol.file.allow", explicit.get("GIT_CONFIG_KEY_1").?);
    try equal("always", explicit.get("GIT_CONFIG_VALUE_1").?);
    try env.put("PROTEAN_QUALIFICATION_GIT_SOURCE", "/dev/null/not-a-directory");
    const fetch_env = buildFetchEnv;
    const invalid = fetch_env(alloc, io, &env, &shared, selected, &out.writer, false);
    try std.testing.expectError(error.GitConfigFailed, invalid);
    try std.testing.expect(std.mem.find(u8, out.written(), "/dev/null/not-a-directory") != null);
}

test "only the fetch disables prompts and preserves unattended Git transport settings" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var caller = std.process.Environ.Map.init(a);
    try tools.isolateConfig(&caller);
    if (std.testing.environ.getPosix("PATH")) |path| try caller.put("PATH", path);
    var out = Writer.Allocating.init(a);
    const policy = [_][3]Text{
        .{ "GIT_TERMINAL_PROMPT", "1", "0" },
        .{ "GIT_ASKPASS", "prompt", "" },
        .{ "SSH_ASKPASS", "ssh-prompt", "" },
        .{ "SSH_ASKPASS_REQUIRE", "force", "never" },
        .{ "GCM_INTERACTIVE", "1", "0" },
        .{ "SSH_AUTH_SOCK", "agent", "agent" },
        .{ "GIT_SSH_COMMAND", "transport", "transport" },
    };
    for (policy) |item| try caller.put(item[0], item[1]);
    const git = AuditorGit{ .env = &caller, .scratch = root };
    const stage = try stageEnvironment(a, io, git, &out.writer);
    for ([_]bool{ false, true }) |local| {
        const fetch = try buildFetchEnv(a, io, &caller, &stage, root, &out.writer, local);
        for (policy) |item| {
            try std.testing.expectEqualStrings(item[2], fetch.get(item[0]).?);
            try std.testing.expectEqualStrings(item[1], stage.get(item[0]).?);
            try std.testing.expectEqualStrings(item[1], caller.get(item[0]).?);
        }
    }
}

test "a rewritten relative fetch follows the selected project even with unusable storage" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    var out = Writer.Allocating.init(a);
    const mirror = try testSetupMirror(&tmp, root, "mirror", &env, &out.writer);
    defer std.testing.allocator.free(mirror.mirror);
    defer std.testing.allocator.free(mirror.sha);
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    try env.put("TMPDIR", root);
    try tmp.dir.createDirPath(io, "project/nested");
    const project = try tmp.dir.realPathFileAlloc(io, "project", a);
    const nested = try tmp.dir.realPathFileAlloc(io, "project/nested", a);
    try testRunGit(&env, &out.writer, &.{ "init", "--quiet", "--template=", project });
    try testRunGit(&env, &out.writer, &.{
        "-C", project, "config", "url.../mirror.insteadOf", auditor_url,
    });
    try env.put("PROTEAN_QUALIFICATION_GIT_SOURCE", nested);
    try tmp.dir.writeFile(io, .{ .sub_path = "busy", .data = "untouched" });
    try env.put("TIGER_STYLE_CACHE_DIR", try std.fs.path.join(a, &.{ root, "busy", "cache" }));
    const git = AuditorGit{ .env = &env, .scratch = root };
    const acquire = acquireAuditorRevision;
    try std.testing.expectError(
        error.OfflineAuditorCacheMissing,
        acquire(a, io, git, root, &out.writer, true, mirror.sha),
    );
    var checkout = try acquire(a, io, git, root, &out.writer, false, mirror.sha);
    defer checkout.deinit(a, io);
    try std.testing.expect(checkout.temporary);
    const marker = try tmp.dir.readFileAlloc(io, "busy", a, .limited(64));
    try std.testing.expectEqualStrings("untouched", marker);
    const fetch = tmp.dir.access(io, "project/.git/FETCH_HEAD", .{});
    try std.testing.expectError(error.FileNotFound, fetch);

    try env.put("TIGER_STYLE_CACHE_DIR", root);
    var cached = try acquire(a, io, git, root, &out.writer, false, mirror.sha);
    defer cached.deinit(a, io);
    try std.testing.expect(!cached.temporary);
    const extra = try std.fs.path.join(a, &.{ cached.path, "preserve" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = extra, .data = "local" });
    for ([_]bool{ true, false }) |offline| {
        var log = Writer.Allocating.init(a);
        const result = acquire(a, io, git, root, &log.writer, offline, mirror.sha);
        if (offline) {
            try std.testing.expectError(error.DirtyCheckout, result);
        } else {
            var fresh = try result;
            defer fresh.deinit(a, io);
            try std.testing.expect(fresh.temporary);
            try verifyPinned(a, io, git, fresh.path, mirror.sha);
        }
        try std.testing.expect(std.mem.find(u8, log.written(), cached.path) != null);
        try std.testing.expect(std.mem.find(u8, log.written(), "DirtyCheckout") != null);
        const data = try std.Io.Dir.cwd().readFileAlloc(io, extra, a, .limited(32));
        try std.testing.expectEqualStrings("local", data);
    }
}

test "a failed refetch reports an existing cache defect separately from a cache miss" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try tools.isolateConfig(&env);
    if (std.testing.environ.getPosix("PATH")) |path| try env.put("PATH", path);
    try env.put("GIT_ALLOW_PROTOCOL", "");
    try env.put("TIGER_STYLE_CACHE_DIR", root);
    try env.put("TMPDIR", root);
    const git = AuditorGit{ .env = &env, .scratch = root };
    for ([_]bool{ false, true }) |damaged| {
        if (damaged) try tmp.dir.createDir(io, auditor_revision, .default_dir);
        var out = Writer.Allocating.init(a);
        const acquire = acquireAuditorRevision;
        const result = acquire(a, io, git, root, &out.writer, false, auditor_revision);
        try std.testing.expectError(error.CommandFailed, result);
        const rejected = std.mem.find(u8, out.written(), "AuditorCacheCorrupted");
        try std.testing.expectEqual(damaged, rejected != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "git fetch") != null);
        try std.testing.expect(std.mem.find(u8, out.written(), "TIGER_STYLE_AUDITOR_DIR") != null);
    }
}

test "shared Git directories retain protected scopes, quoting and resets" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    const path = "/shared/a \"b\"\\c\nd ";
    const records = "system\x00safe.directory\n/a\x00" ++
        "global\x00safe.directory\x00global\x00safe.directory\n" ++ path ++
        "\x00local\x00safe.directory\n*\x00command\x00safe.directory\n/c\x00";
    const equal = std.testing.expectEqualStrings;
    var env = std.process.Environ.Map.init(alloc);
    try equal("config", checkout_verifier.gitSubcommand(&tools.directory_query));
    try tools.directoryPolicy(io, &env, records, null);
    try equal("1", env.get("GIT_CONFIG_COUNT").?);
    try equal("/c", env.get("GIT_CONFIG_VALUE_0").?);
    try tools.isolateConfig(&env);
    if (std.testing.environ.getPosix("PATH")) |p| try env.put("PATH", p);
    try tools.directoryPolicy(io, &env, records, root);
    try equal("1", env.get("GIT_CONFIG_COUNT").?);
    try equal("/c", env.get("GIT_CONFIG_VALUE_0").?);
    const config = env.get("GIT_CONFIG_GLOBAL").?;
    var diagnostics = Writer.Allocating.init(alloc);
    const read = try runCapture(alloc, io, &env, &diagnostics.writer, &.{
        "config", "--file", config, "-z", "--get-all", "safe.directory",
    }, 4096);
    try equal("/a\x00\x00" ++ path ++ "\x00", read);
}

test "distinguish missing cache metadata from an unavailable Git" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try testScratch();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("PATH", "/dev/null");
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    const verify = verifyPinned;
    const git = AuditorGit{ .env = &env, .scratch = root };
    try std.testing.expectError(
        error.AuditorCacheCorrupted,
        verify(alloc, io, git, root, auditor_revision),
    );
    try tmp.dir.createDir(io, ".git", .default_dir);
    const unavailable = error.ExecutableNotFound;
    try env.put("TIGER_STYLE_CACHE_DIR", root);
    const meta = try std.fs.path.join(alloc, &.{ auditor_revision, ".git" });
    defer alloc.free(meta);
    try tmp.dir.createDirPath(io, meta);
    const acquire = acquireAuditorRevision;
    for ([_]bool{ true, false }) |offline| {
        var log = Writer.Allocating.init(alloc);
        defer log.deinit();
        const result = acquire(alloc, io, git, root, &log.writer, offline, auditor_revision);
        try std.testing.expectError(unavailable, result);
        try std.testing.expect(std.mem.find(u8, log.written(), root) != null);
        try std.testing.expect(std.mem.find(u8, log.written(), "ExecutableNotFound") != null);
    }
    try std.testing.expectError(unavailable, verify(alloc, io, git, root, auditor_revision));
    try std.testing.expectError(unavailable, resolveRepoRoot(alloc, io, &env, &out.writer, root));
    const fetch = buildFetchEnv(alloc, io, &env, &env, root, &out.writer, false);
    try std.testing.expectError(unavailable, fetch);
}

test "exportVerifiedCheckout exports exact pinned commit and rejects corrupt cache" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try testScratch();
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(tmp_path);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, tmp_path, "mirror", &env, &out.writer);
    defer alloc.free(fixture.mirror);
    defer alloc.free(fixture.sha);
    // The fetch helper's XDG settings must not transform the staged source.
    try env.put("XDG_CONFIG_HOME", tmp_path);
    try tmp.dir.createDir(io, "git", .default_dir);
    const attrs = "git/attributes";
    try tmp.dir.writeFile(io, .{ .sub_path = attrs, .data = "*.zig text eol=crlf\n" });

    const cache_dest = try std.fs.path.join(alloc, &.{ tmp_path, "cached", fixture.sha });
    defer alloc.free(cache_dest);
    const git = AuditorGit{ .env = &env, .scratch = tmp_path };
    var checkout = try exportVerifiedCheckout(
        alloc,
        io,
        git,
        fixture.mirror,
        &out.writer,
        fixture.mirror,
        fixture.sha,
        cache_dest,
    );
    defer checkout.deinit(alloc, io);
    try std.testing.expect(!checkout.temporary);
    const verify = verifyPinned;
    try verify(alloc, io, git, checkout.path, fixture.sha);
    const wrong = verify(alloc, io, git, checkout.path, auditor_revision);
    try std.testing.expectError(error.AuditorRevisionMismatch, wrong);

    try testRunGit(&env, &out.writer, &.{
        "-C", checkout.path, "update-index", "--assume-unchanged", "a.zig",
    });
    const cached = try tmp.dir.openDir(io, checkout.path, .{});
    defer cached.close(io);
    try cached.writeFile(io, .{ .sub_path = "a.zig", .data = "changed\n" });
    const changed = verify(alloc, io, git, checkout.path, fixture.sha);
    try std.testing.expectError(error.BlobMismatch, changed);

    try checkCompetingCache(tmp.dir, git, fixture.mirror, fixture.sha);
}

fn checkCompetingCache(tmp: std.Io.Dir, git: AuditorGit, mirror: Text, revision: Text) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var log = Writer.Allocating.init(alloc);
    defer log.deinit();
    try tmp.createDir(io, "corrupt", .default_dir);
    const marker = "corrupt/stray.txt";
    try tmp.writeFile(io, .{ .sub_path = marker, .data = "bad" });
    const dest = try tmp.realPathFileAlloc(io, "corrupt", alloc);
    defer alloc.free(dest);
    const rejected = verifyPinned(alloc, io, git, dest, revision);
    try std.testing.expectError(error.AuditorCacheCorrupted, rejected);
    const exportStage = exportVerifiedCheckout;
    var stage = try exportStage(alloc, io, git, mirror, &log.writer, mirror, revision, dest);
    const path = owned: {
        defer stage.deinit(alloc, io);
        try std.testing.expect(stage.temporary);
        try std.testing.expect(!std.mem.eql(u8, dest, stage.path));
        try verifyPinned(alloc, io, git, stage.path, revision);
        try std.testing.expect(std.mem.find(u8, log.written(), dest) != null);
        try std.testing.expect(std.mem.find(u8, log.written(), "AuditorCacheCorrupted") != null);
        break :owned try alloc.dupe(u8, stage.path);
    };
    defer alloc.free(path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("bad", try tmp.readFile(io, marker, &buf));
}

test "a local mirror uses Git's file policy before narrowing an allowed fetch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try testScratch();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("TMPDIR", root);
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, root, "mirror", &env, &out.writer);
    defer alloc.free(fixture.mirror);
    defer alloc.free(fixture.sha);
    try env.put("TIGER_STYLE_AUDITOR_DIR", fixture.mirror);
    try env.put("GIT_PROTOCOL_FROM_USER", "0");
    try env.put("GIT_CONFIG_COUNT", "1");
    try env.put("GIT_CONFIG_KEY_0", "protocol.file.allow");
    const Case = struct { policy: []const u8, list: ?[]const u8 = null, allowed: bool };
    for ([_]Case{
        .{ .policy = "never", .allowed = false },
        .{ .policy = "user", .allowed = false },
        .{ .policy = "always", .allowed = true },
        .{ .policy = "never", .list = "file:https", .allowed = true },
    }) |case| {
        try env.put("GIT_CONFIG_VALUE_0", case.policy);
        _ = env.swapRemove("GIT_ALLOW_PROTOCOL");
        if (case.list) |list| try env.put("GIT_ALLOW_PROTOCOL", list);
        const acquire = acquireAuditorRevision;
        const git = AuditorGit{ .env = &env, .scratch = root };
        if (acquire(alloc, io, git, ".", &out.writer, true, fixture.sha)) |ok| {
            var checkout = ok;
            defer checkout.deinit(alloc, io);
            try std.testing.expect(case.allowed);
        } else |err| {
            try std.testing.expect(!case.allowed);
            try std.testing.expectEqual(error.CommandFailed, err);
        }
    }
}

test "mirror access follows the selected project even though fetch runs in a new stage" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = try testScratch();
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("TMPDIR", root);
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, root, "mirror", &env, &out.writer);
    defer alloc.free(fixture.mirror);
    defer alloc.free(fixture.sha);
    const project = try std.fs.path.join(alloc, &.{ root, "project" });
    defer alloc.free(project);
    try testRunGit(&env, &out.writer, &.{ "init", "--quiet", "--template=", project });
    try env.put("TIGER_STYLE_AUDITOR_DIR", fixture.mirror);

    for ([_]bool{ false, true }) |allow| {
        const policy = if (allow) "always" else "never";
        _ = env.swapRemove("GIT_CONFIG");
        try testRunGit(&env, &out.writer, &.{
            "-C", project, "config", "protocol.file.allow", policy,
        });
        try env.put("GIT_CONFIG", "/dev/null");
        try env.put("GIT_PROTOCOL_FROM_USER", if (allow) "0" else "1");
        const acquire = acquireAuditorRevision;
        const git = AuditorGit{ .env = &env, .scratch = root };
        if (acquire(alloc, io, git, project, &out.writer, true, fixture.sha)) |ok| {
            var checkout = ok;
            defer checkout.deinit(alloc, io);
            try std.testing.expect(allow);
        } else |err| {
            try std.testing.expect(!allow);
            try std.testing.expectEqual(error.CommandFailed, err);
        }
    }
}

test "relative local auditor mirror resolves against caller working directory" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, tmp_path, "rel-mirror", &env, &out.writer);
    defer std.testing.allocator.free(fixture.mirror);
    defer std.testing.allocator.free(fixture.sha);

    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(cwd_path);
    const relative = try std.fs.path.relativePosix(
        std.testing.allocator,
        cwd_path,
        cwd_path,
        fixture.mirror,
    );
    defer std.testing.allocator.free(relative);
    try std.testing.expect(!std.fs.path.isAbsolute(relative));
    try env.put("TIGER_STYLE_AUDITOR_DIR", relative);
    const git = AuditorGit{ .env = &env, .scratch = tmp_path };
    for ([_][]const u8{ "", "https:filex" }) |denied| {
        try env.put("GIT_ALLOW_PROTOCOL", denied);
        try std.testing.expectError(
            error.FileTransportDenied,
            acquireAuditorRevision(
                std.testing.allocator,
                std.testing.io,
                git,
                ".",
                &out.writer,
                true,
                fixture.sha,
            ),
        );
    }
    try env.put("GIT_ALLOW_PROTOCOL", "https:file:ssh");
    var checkout = try acquireAuditorRevision(
        std.testing.allocator,
        std.testing.io,
        git,
        ".",
        &out.writer,
        true,
        fixture.sha,
    );
    defer checkout.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(checkout.temporary);
}
