const std = @import("std");
const tools = @import("environment.zig");
const private_git = @import("auditor_git.zig");
const foreground = @import("process.zig").foreground;

pub const auditor_url = "https://github.com/tkersey/skills-zig.git";
pub const auditor_revision = "60e112f78c5de71958a288cbe4f723ca73116153";
const default_auditor_flags = [_][]const u8{"--forbid-global-capabilities"};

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
    scratch: ?[]const u8 = null,
    head: []const u8 = "HEAD",
    offline: bool = false,
};

const AuditorCheckout = struct {
    path: []u8,
    temporary: bool,

    fn deinit(self: *AuditorCheckout, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.temporary) {
            std.Io.Dir.cwd().deleteTree(io, self.path) catch |err| {
                std.debug.print("warning: failed to clean {s}: {s}\n", .{
                    self.path,
                    @errorName(err),
                });
            };
        }
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    try private_git.enter(init, argv);
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &.{});
    const stderr = &stderr_writer.interface;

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
    try anchorEnvironment(&git_env, try std.process.currentPathAlloc(init.io, arena));
    var lease = try private_git.prepare(init, &git_env);
    defer lease.deinit(init.io);

    const repo_root = try resolveRepoRoot(allocator, init.io, &git_env, stderr, options.source);
    defer allocator.free(repo_root);

    var auditor = try acquireAuditorRevision(
        allocator,
        init.io,
        &git_env,
        repo_root,
        stderr,
        options.offline,
        auditor_revision,
    );
    defer auditor.deinit(allocator, init.io);

    const main_path = try std.fs.path.join(arena, &.{ auditor.path, "tools/tiger_style/main.zig" });
    const auditor_main = try std.Io.Dir.cwd().realPathFileAlloc(init.io, main_path, arena);
    const zig_exe = try prepareCompiler(arena, init.io, &git_env);
    if (!git_env.contains("ZIG_LOCAL_CACHE_DIR"))
        try git_env.put("ZIG_LOCAL_CACHE_DIR", lease.root);

    try stderr.print(
        "TigerStyle: head={s} auditor={s}\n",
        .{ options.head, auditor_revision },
    );
    // Both compiler invocations may use Git to select the toolchain.
    // Only the emitted test program gets the fixture environment.
    const tests = try std.fs.path.join(arena, &.{ lease.root, "tests" });
    const emit = try std.fmt.allocPrint(arena, "-femit-bin={s}", .{tests});
    if (!try runChildStreaming(allocator, init.io, repo_root, &git_env, &.{
        zig_exe, "test", auditor_main, "--test-no-exec", emit,
    })) return 2;
    var test_env = try privateEnvironment(allocator, &git_env);
    defer test_env.deinit();
    const path = try std.mem.join(arena, ":", &.{ lease.root, git_env.get("PATH").? });
    try test_env.put("PATH", path);
    const scratch = options.scratch orelse lease.root;
    if (!try runChildStreaming(allocator, init.io, scratch, &test_env, &.{tests})) return 2;

    var audit_argv: std.ArrayList([]const u8) = .empty;
    defer audit_argv.deinit(allocator);
    try audit_argv.appendSlice(allocator, &.{
        zig_exe, "run", auditor_main, "--", "audit-commit", "--head", options.head,
    });
    try audit_argv.appendSlice(allocator, &default_auditor_flags);
    if (!try runChildStreaming(allocator, init.io, repo_root, &git_env, audit_argv.items)) return 2;
    return 0;
}

fn parseOptions(argv: []const []const u8) !Options {
    var options: Options = .{};
    var saw_head = false;
    var index: usize = 1;
    if (argv.len > 1 and std.mem.eql(u8, argv[1], "--build")) {
        if (argv.len < 4) return error.MissingPath;
        options.source = argv[2];
        options.scratch = argv[3];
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

fn anchorEnvironment(env: *std.process.Environ.Map, cwd: []const u8) !void {
    try tools.anchorPaths(env, cwd, &tools.compiler_inputs);
    try tools.anchorPaths(env, cwd, &tools.caches);
    try tools.anchorPaths(env, cwd, &.{
        "HOME",       "TMPDIR",            "XDG_CACHE_HOME",    "XDG_CONFIG_HOME",
        "GIT_CONFIG", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_GLOBAL",
    });
}

fn prepareCompiler(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) ![]const u8 {
    const name = resolveZigExecutable(env);
    if (std.mem.indexOfScalar(u8, name, '/') == null)
        return (try tools.select(arena, io, env, name)).exe;
    return tools.anchored(arena, try std.process.currentPathAlloc(io, arena), name);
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
    const out = try runCapture(
        allocator,
        io,
        env,
        writer,
        &.{ "-C", source, "rev-parse", "--show-toplevel" },
        4096,
    );
    defer allocator.free(out);
    const root = std.mem.cutSuffix(u8, out, "\n") orelse return error.InvalidRoot;
    if (!std.fs.path.isAbsolute(root)) return error.InvalidRoot;
    return allocator.dupe(u8, root);
}

fn acquireAuditorRevision(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_env: *const std.process.Environ.Map,
    repo_root: []const u8,
    writer: anytype,
    offline: bool,
    expected_revision: []const u8,
) !AuditorCheckout {
    if (git_env.get("TIGER_STYLE_AUDITOR_DIR")) |local_source| {
        if (local_source.len > 0) {
            // Resolve relative mirrors against caller CWD before git runs with -C stage_dir.
            const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, local_source, allocator);
            defer allocator.free(resolved);
            return exportVerifiedCheckout(
                allocator,
                io,
                git_env,
                writer,
                resolved,
                expected_revision,
                null,
            );
        }
    }

    const cache_path = try resolveCachePath(allocator, git_env, expected_revision);
    defer if (cache_path) |p| allocator.free(p);

    if (cache_path) |cached| {
        if (try isVerifiedCleanCheckout(allocator, io, git_env, cached, expected_revision)) {
            return .{ .path = try allocator.dupe(u8, cached), .temporary = false };
        }
    }

    if (offline) {
        try writer.print(
            "TigerStyle offline mode requires cached auditor {s} or TIGER_STYLE_AUDITOR_DIR.\n",
            .{expected_revision},
        );
        return error.OfflineAuditorCacheMissing;
    }

    var fetch_env = try buildFetchEnv(allocator, io, git_env, repo_root);
    defer fetch_env.deinit();
    return exportVerifiedCheckout(
        allocator,
        io,
        &fetch_env,
        writer,
        auditor_url,
        expected_revision,
        cache_path,
    );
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
    repo_root: []const u8,
) !std.process.Environ.Map {
    const config_source = git_env.get("PROTEAN_QUALIFICATION_GIT_SOURCE") orelse repo_root;
    return transportEnvironment(allocator, io, git_env, config_source, .online);
}

fn transportEnvironment(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_env: *const std.process.Environ.Map,
    config_source: []const u8,
    comptime kind: enum { online, mirror },
) !std.process.Environ.Map {
    var env = try git_env.clone(allocator);
    errdefer env.deinit();
    // GIT_CONFIG acts as --file for git config alone. Read the settings
    // that a fetch in the selected project would actually consult.
    _ = env.swapRemove("GIT_CONFIG");
    // Guarantee a match so stderr tracing and a failed query are unambiguous.
    const transport_pattern = switch (kind) {
        .online => "^(url|http|https|credential|protocol|transfer)\\." ++
            "|^core\\.(sshcommand|gitproxy|askpass)$|^praxis\\.transportprobe$",
        .mirror => "^(protocol(\\.file)?\\.allow|praxis\\.transportprobe)$",
    };
    const transport_res = try captureGit(allocator, io, &env, &.{
        "-C",              config_source, "-c", "praxis.transportprobe=1",
        "config",          "--includes",  "-z", "--get-regexp",
        transport_pattern,
    }, config_bytes_max, 64 * 1024);
    defer allocator.free(transport_res.stdout);
    defer allocator.free(transport_res.stderr);
    if (transport_res.term != .exited or transport_res.term.exited != 0)
        return error.GitConfigFailed;

    try tools.isolateConfig(&env);
    // Helpers run only during fetch and need their caller-relative settings.
    if (kind == .online) {
        if (git_env.get("XDG_CONFIG_HOME")) |xdg| {
            try env.put("XDG_CONFIG_HOME", xdg);
        } else {
            _ = env.swapRemove("XDG_CONFIG_HOME");
        }
    }
    var count: usize = 0;
    var entries = std.mem.tokenizeScalar(u8, transport_res.stdout, 0);
    while (entries.next()) |record| {
        const newline = std.mem.indexOfScalar(u8, record, '\n');
        const key = if (newline) |nl| record[0..nl] else record;
        if (std.mem.eql(u8, key, "praxis.transportprobe")) continue;
        const val = if (newline) |nl| record[nl + 1 ..] else "true";
        const key_var = try std.fmt.allocPrint(allocator, "GIT_CONFIG_KEY_{d}", .{count});
        defer allocator.free(key_var);
        const val_var = try std.fmt.allocPrint(allocator, "GIT_CONFIG_VALUE_{d}", .{count});
        defer allocator.free(val_var);
        try env.put(key_var, key);
        try env.put(val_var, val);
        count += 1;
    }
    const count_str = try std.fmt.allocPrint(allocator, "{d}", .{count});
    defer allocator.free(count_str);
    try env.put("GIT_CONFIG_COUNT", count_str);
    return env;
}

fn isVerifiedCleanCheckout(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    path: []const u8,
    expected_revision: []const u8,
) !bool {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (stat.kind != .directory) return false;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // Do not let a missing cache checkout select a repository above it.
    const git = try std.fs.path.join(arena.allocator(), &.{ path, ".git" });
    const metadata = cwd.statFile(io, git, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (metadata.kind != .directory and metadata.kind != .file) return false;
    const verify = @import("checkout.zig").verifyAuditor;
    const source = verify(arena.allocator(), io, env, path) catch |err| switch (err) {
        error.NotCheckoutRoot,
        error.DirtyCheckout,
        error.BlobMismatch,
        error.IndexMismatch,
        error.PathMismatch,
        => return false,
        else => return err,
    };
    return std.mem.eql(u8, source.commit, expected_revision);
}

fn exportVerifiedCheckout(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    source_url: []const u8,
    expected_revision: []const u8,
    cache_destination: ?[]const u8,
) !AuditorCheckout {
    const tmp = env.get("TMPDIR") orelse "";
    const tmp_root = if (tmp.len == 0) "/tmp" else tmp;
    var random: [8]u8 = undefined;
    io.random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    var stage_parent = tmp_root;
    var publish_dest: ?[]const u8 = null;
    if (cache_destination) |dest| {
        const candidate = std.fs.path.dirname(dest) orelse tmp_root;
        const ok = blk: {
            std.Io.Dir.cwd().createDirPath(io, candidate) catch |err| switch (err) {
                error.AccessDenied, error.ReadOnlyFileSystem => break :blk false,
                else => return err,
            };
            break :blk true;
        };
        if (ok) {
            stage_parent = candidate;
            publish_dest = dest;
        }
    }
    var stage_dir: ?[]u8 = try std.fmt.allocPrint(
        allocator,
        "{s}/tiger-style-auditor-{s}",
        .{ stage_parent, suffix },
    );
    var stage_on_disk = false;
    defer if (stage_dir) |dir| {
        if (stage_on_disk) {
            std.Io.Dir.cwd().deleteTree(io, dir) catch |err| {
                std.debug.print("warning: cleanup failed: {s}\n", .{@errorName(err)});
            };
        }
        allocator.free(dir);
    };

    try std.Io.Dir.cwd().createDir(io, stage_dir.?, .fromMode(0o700));
    stage_on_disk = true;
    try populateAuditorStage(
        allocator,
        io,
        env,
        writer,
        stage_dir.?,
        source_url,
        expected_revision,
    );

    if (publish_dest) |dest| {
        if (publishToCache(io, stage_dir.?, dest)) {
            stage_on_disk = false;
            if (try isVerifiedCleanCheckout(allocator, io, env, dest, expected_revision)) {
                return .{ .path = try allocator.dupe(u8, dest), .temporary = false };
            }
            return error.AuditorCacheCorrupted;
        }
    }
    const owned = stage_dir.?;
    stage_dir = null;
    return .{ .path = owned, .temporary = true };
}

// Git versions differ on the default file policy. Ask the selected Git in
// the empty stage, without URL rewrites or contact with the mirror. Only
// then narrow the real fetch and its descendants to local files.
fn mirrorEnvironment(
    allocator: std.mem.Allocator,
    io: std.Io,
    caller: *const std.process.Environ.Map,
    writer: anytype,
    stage: []const u8,
) !std.process.Environ.Map {
    if (caller.get("GIT_ALLOW_PROTOCOL")) |allowed| {
        var protocols = std.mem.splitScalar(u8, allowed, ':');
        while (protocols.next()) |protocol| {
            if (std.mem.eql(u8, protocol, "file")) break;
        } else return error.FileTransportDenied;
    } else {
        var policy = try transportEnvironment(allocator, io, caller, stage, .mirror);
        defer policy.deinit();
        const refs = try runCapture(allocator, io, &policy, writer, &.{
            "-C", stage, "ls-remote", ".",
        }, 4096);
        allocator.free(refs);
    }
    var env = try privateEnvironment(allocator, caller);
    errdefer env.deinit();
    try env.put("GIT_ALLOW_PROTOCOL", "file");
    return env;
}

fn populateAuditorStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    stage_dir: []const u8,
    source_url: []const u8,
    expected_revision: []const u8,
) !void {
    var private = try privateEnvironment(allocator, env);
    defer private.deinit();
    const init_out = try runCapture(allocator, io, &private, writer, &.{
        "init", "--quiet", "--object-format=sha1", "--template=", stage_dir,
    }, 4096);
    allocator.free(init_out);

    var local = if (std.fs.path.isAbsolute(source_url))
        try mirrorEnvironment(allocator, io, env, writer, stage_dir)
    else
        null;
    defer if (local) |*settings| settings.deinit();
    const fetch_env = if (local) |*settings| settings else env;
    const fetch_out = try runCapture(allocator, io, fetch_env, writer, &.{
        "-C",
        stage_dir,
        "-c",
        "core.hooksPath=/dev/null",
        "fetch",
        "--quiet",
        "--no-tags",
        "--depth=1",
        source_url,
        expected_revision,
    }, 4096);
    allocator.free(fetch_out);

    const checkout_out = try runCapture(allocator, io, &private, writer, &.{
        "-C",
        stage_dir,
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

    if (!try isVerifiedCleanCheckout(allocator, io, &private, stage_dir, expected_revision)) {
        try writer.writeAll("TigerStyle auditor revision mismatch.\n");
        return error.AuditorRevisionMismatch;
    }
}

fn publishToCache(io: std.Io, stage_dir: []const u8, destination: []const u8) bool {
    std.Io.Dir.rename(std.Io.Dir.cwd(), stage_dir, std.Io.Dir.cwd(), destination, io) catch |err| {
        if (err == error.PathAlreadyExists or err == error.DirNotEmpty) {
            std.Io.Dir.cwd().deleteTree(io, stage_dir) catch |cleanup_err| {
                std.debug.print("warning: stage cleanup failed: {s}\n", .{@errorName(cleanup_err)});
            };
            return true;
        }
        return false;
    };
    return true;
}

fn captureGit(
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
    const git = try tools.select(arena, io, env, "git");
    return foreground(allocator, io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ &.{git.exe}, args }),
        .cwd = .inherit,
        .env = env,
        .limit = stdout_limit,
    }, stderr_limit);
}

fn runCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    args: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    const result = try captureGit(allocator, io, env, args, stdout_limit, 1024 * 1024);
    defer allocator.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    defer allocator.free(result.stdout);
    const message = std.mem.trim(u8, result.stderr, " \t\r\n");
    try writer.print("command failed: git stderr={s}\n", .{message});
    return error.CommandFailed;
}

fn runChildStreaming(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_path: []const u8,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !bool {
    const result = try foreground(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .env = env,
        .limit = output_bytes_max,
    }, output_bytes_max);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.stdout.len > 0) try std.Io.File.stdout().writeStreamingAll(io, result.stdout);
    if (result.stderr.len > 0) try std.Io.File.stderr().writeStreamingAll(io, result.stderr);
    return result.term == .exited and result.term.exited == 0;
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
    try std.testing.expectEqualStrings("out:cache", build.scratch.?);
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
    try anchorEnvironment(&caller, "/work");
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
            &git_env,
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
    try testRunGit(env, out, &.{ "-C", mirror, "init", "--quiet" });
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
    var empty = try buildFetchEnv(alloc, io, &env, selected);
    defer empty.deinit();
    try std.testing.expectEqualStrings("0", empty.get("GIT_CONFIG_COUNT").?);
    try std.testing.expect(empty.get("XDG_CONFIG_HOME") == null);
    try testRunGit(&env, &out.writer, &.{
        "-C", selected, "config", "protocol.file.allow", "always",
    });
    try env.put("GIT_CONFIG", "/dev/null");
    try env.put("XDG_CONFIG_HOME", "helpers");
    try anchorEnvironment(&env, root);
    var fetch = try buildFetchEnv(alloc, io, &env, selected);
    defer fetch.deinit();
    const helpers = try std.fs.path.join(alloc, &.{ root, "helpers" });
    defer alloc.free(helpers);
    try std.testing.expectEqualStrings(helpers, fetch.get("XDG_CONFIG_HOME").?);
    try std.testing.expect(fetch.get("GIT_CONFIG") == null);
    try std.testing.expectEqualStrings("1", fetch.get("GIT_CONFIG_COUNT").?);
    try std.testing.expectEqualStrings("protocol.file.allow", fetch.get("GIT_CONFIG_KEY_0").?);
    try std.testing.expectEqualStrings("always", fetch.get("GIT_CONFIG_VALUE_0").?);
    try env.put("PROTEAN_QUALIFICATION_GIT_SOURCE", selected);
    var explicit = try buildFetchEnv(alloc, io, &env, "/absent");
    defer explicit.deinit();
    try std.testing.expectEqualStrings("always", explicit.get("GIT_CONFIG_VALUE_0").?);
    try env.put("PROTEAN_QUALIFICATION_GIT_SOURCE", "/dev/null/not-a-directory");
    try std.testing.expectError(error.GitConfigFailed, buildFetchEnv(alloc, io, &env, selected));
}

test "missing metadata is a miss but an unavailable Git is an operational failure" {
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
    const verify = isVerifiedCleanCheckout;
    try std.testing.expect(!try verify(alloc, io, &env, root, auditor_revision));
    try tmp.dir.createDir(io, ".git", .default_dir);
    const unavailable = error.ExecutableNotFound;
    try std.testing.expectError(unavailable, verify(alloc, io, &env, root, auditor_revision));
    try std.testing.expectError(unavailable, resolveRepoRoot(alloc, io, &env, &out.writer, root));
    try std.testing.expectError(unavailable, buildFetchEnv(alloc, io, &env, root));
}

test "exportVerifiedCheckout exports exact pinned commit and rejects corrupt cache" {
    var tmp = try testScratch();
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, tmp_path, "mirror", &env, &out.writer);
    defer std.testing.allocator.free(fixture.mirror);
    defer std.testing.allocator.free(fixture.sha);
    // The fetch helper's XDG settings must not transform the staged source.
    try env.put("XDG_CONFIG_HOME", tmp_path);
    try tmp.dir.createDir(std.testing.io, "git", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "git/attributes",
        .data = "*.zig text eol=crlf\n",
    });

    const cache_dest = try std.fs.path.join(
        std.testing.allocator,
        &.{ tmp_path, "cached", fixture.sha },
    );
    defer std.testing.allocator.free(cache_dest);
    var checkout = try exportVerifiedCheckout(
        std.testing.allocator,
        std.testing.io,
        &env,
        &out.writer,
        fixture.mirror,
        fixture.sha,
        cache_dest,
    );
    defer checkout.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(!checkout.temporary);
    const verify = isVerifiedCleanCheckout;
    const a = std.testing.allocator;
    try std.testing.expect(try verify(a, std.testing.io, &env, checkout.path, fixture.sha));

    try testRunGit(&env, &out.writer, &.{
        "-C", checkout.path, "update-index", "--assume-unchanged", "a.zig",
    });
    const cached = try tmp.dir.openDir(std.testing.io, checkout.path, .{});
    defer cached.close(std.testing.io);
    try cached.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "changed\n" });
    try std.testing.expect(!try verify(a, std.testing.io, &env, checkout.path, fixture.sha));

    // Non-empty corrupt cache directory must fail cleanly without double-free.
    const corrupt_dest = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "corrupt" });
    defer std.testing.allocator.free(corrupt_dest);
    try tmp.dir.createDir(std.testing.io, "corrupt", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "corrupt/stray.txt", .data = "bad" });
    try std.testing.expectError(
        error.AuditorCacheCorrupted,
        exportVerifiedCheckout(
            std.testing.allocator,
            std.testing.io,
            &env,
            &out.writer,
            fixture.mirror,
            fixture.sha,
            corrupt_dest,
        ),
    );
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
        if (acquire(alloc, io, &env, ".", &out.writer, true, fixture.sha)) |ok| {
            var checkout = ok;
            defer checkout.deinit(alloc, io);
            try std.testing.expect(case.allowed);
        } else |err| {
            try std.testing.expect(!case.allowed);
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
    for ([_][]const u8{ "", "https:filex" }) |denied| {
        try env.put("GIT_ALLOW_PROTOCOL", denied);
        try std.testing.expectError(
            error.FileTransportDenied,
            acquireAuditorRevision(
                std.testing.allocator,
                std.testing.io,
                &env,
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
        &env,
        ".",
        &out.writer,
        true,
        fixture.sha,
    );
    defer checkout.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(checkout.temporary);
}
