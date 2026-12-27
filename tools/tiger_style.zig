const std = @import("std");
const tools = @import("environment.zig");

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
    scratch: []const u8 = ".",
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
    var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});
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

    const repo_root = try resolveRepoRoot(allocator, init.io, &git_env, stderr, options.source);
    defer allocator.free(repo_root);

    var auditor = try acquireAuditor(
        allocator,
        init.io,
        init.environ_map,
        &git_env,
        stderr,
        options.offline,
    );
    defer auditor.deinit(allocator, init.io);

    const arena = init.arena.allocator();
    const main_path = try std.fs.path.join(arena, &.{ auditor.path, "tools/tiger_style/main.zig" });
    const auditor_main = try std.Io.Dir.cwd().realPathFileAlloc(init.io, main_path, arena);
    const zig_exe = try prepareCompiler(arena, init.io, &git_env);

    try stderr.print(
        "TigerStyle: head={s} auditor={s}\n",
        .{ options.head, auditor_revision },
    );
    // The auditor's self-tests create private commits. They must run with
    // just Git, even when the user's normal commits require a signing tool.
    try isolateConfig(&git_env);
    if (!try runChildStreaming(allocator, init.io, options.scratch, &git_env, &.{
        zig_exe, "test", auditor_main,
    })) return 2;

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

fn prepareCompiler(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
) ![]const u8 {
    const name = resolveZigExecutable(env);
    const git = try tools.select(arena, io, env, "git");
    const zig = if (std.mem.indexOfScalar(u8, name, '/') == null)
        (try tools.select(arena, io, env, name)).exe
    else
        try tools.anchored(arena, try std.process.currentPathAlloc(io, arena), name);
    try env.put("PATH", git.env.get("PATH").?);
    return zig;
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
        null,
        env,
        writer,
        &.{ "git", "-C", source, "rev-parse", "--show-toplevel" },
        4096,
    );
    defer allocator.free(out);
    return allocator.dupe(u8, std.mem.trim(u8, out, " \t\r\n"));
}

fn acquireAuditor(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_env: *const std.process.Environ.Map,
    git_env: *const std.process.Environ.Map,
    writer: anytype,
    offline: bool,
) !AuditorCheckout {
    return acquireAuditorRevision(
        allocator,
        io,
        raw_env,
        git_env,
        writer,
        offline,
        auditor_revision,
    );
}

fn acquireAuditorRevision(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_env: *const std.process.Environ.Map,
    git_env: *const std.process.Environ.Map,
    writer: anytype,
    offline: bool,
    expected_revision: []const u8,
) !AuditorCheckout {
    if (raw_env.get("TIGER_STYLE_AUDITOR_DIR")) |local_source| {
        if (local_source.len > 0) {
            // Resolve relative mirrors against caller CWD before git runs with -C stage_dir.
            const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, local_source, allocator);
            defer allocator.free(resolved);
            var local_env = try git_env.clone(allocator);
            defer local_env.deinit();
            try isolateConfig(&local_env);
            try local_env.put("GIT_ALLOW_PROTOCOL", "file");
            return exportVerifiedCheckout(
                allocator,
                io,
                &local_env,
                writer,
                resolved,
                expected_revision,
                null,
            );
        }
    }

    const cache_path = try resolveCachePath(allocator, raw_env, expected_revision);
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

    var fetch_env = try buildFetchEnv(allocator, io, git_env, raw_env);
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

fn isolateConfig(env: *std.process.Environ.Map) !void {
    const keys = [_][]const u8{
        "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT",
    };
    for (keys) |key| _ = env.swapRemove(key);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
}

fn buildFetchEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_env: *const std.process.Environ.Map,
    raw_env: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var env = try git_env.clone(allocator);
    errdefer env.deinit();
    const config_source = raw_env.get("PROTEAN_QUALIFICATION_GIT_SOURCE") orelse ".";
    const transport_pattern =
        "^(url|http|https|credential|protocol|transfer)\\.|^core\\.(sshcommand|gitproxy|askpass)$";
    const transport_res = try std.process.run(allocator, io, .{
        .argv = &.{
            "git",
            "-C",
            config_source,
            "config",
            "--includes",
            "-z",
            "--get-regexp",
            transport_pattern,
        },
        .environ_map = git_env,
        .stdout_limit = .limited(config_bytes_max),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(transport_res.stdout);
    defer allocator.free(transport_res.stderr);

    try isolateConfig(&env);

    var count: usize = 0;
    if (transport_res.term == .exited and transport_res.term.exited == 0) {
        var entries = std.mem.splitScalar(u8, transport_res.stdout, 0);
        while (entries.next()) |record| {
            if (record.len == 0) continue;
            const newline = std.mem.indexOfScalar(u8, record, '\n');
            const key = if (newline) |nl| record[0..nl] else record;
            const val = if (newline) |nl| record[nl + 1 ..] else "true";
            const key_var = try std.fmt.allocPrint(allocator, "GIT_CONFIG_KEY_{d}", .{count});
            defer allocator.free(key_var);
            const val_var = try std.fmt.allocPrint(allocator, "GIT_CONFIG_VALUE_{d}", .{count});
            defer allocator.free(val_var);
            try env.put(key_var, key);
            try env.put(val_var, val);
            count += 1;
        }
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
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch {
        return false;
    };
    if (stat.kind != .directory) return false;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const verify = @import("checkout.zig").verifyAuditor;
    const source = verify(arena.allocator(), io, env, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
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
    const tmp_root = env.get("TMPDIR") orelse "/tmp";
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

fn populateAuditorStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    stage_dir: []const u8,
    source_url: []const u8,
    expected_revision: []const u8,
) !void {
    const init_out = try runCapture(allocator, io, null, env, writer, &.{
        "git", "init", "--quiet", "--object-format=sha1", "--template=", stage_dir,
    }, 4096);
    allocator.free(init_out);

    const fetch_out = try runCapture(allocator, io, null, env, writer, &.{
        "git",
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

    const checkout_out = try runCapture(allocator, io, null, env, writer, &.{
        "git",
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

    if (!try isVerifiedCleanCheckout(allocator, io, env, stage_dir, expected_revision)) {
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

fn runCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_path: ?[]const u8,
    env: *const std.process.Environ.Map,
    writer: anytype,
    argv: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .environ_map = env,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    defer allocator.free(result.stdout);
    const message = std.mem.trim(u8, result.stderr, " \t\r\n");
    try writer.print("command failed: {s} stderr={s}\n", .{ argv[0], message });
    return error.CommandFailed;
}

fn runChildStreaming(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_path: []const u8,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !bool {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .environ_map = env,
        .stdout_limit = .limited(output_bytes_max),
        .stderr_limit = .limited(output_bytes_max),
    });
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
    try std.testing.expectEqualStrings("out:cache", build.scratch);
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
        acquireAuditor(std.testing.allocator, std.testing.io, &raw, &git_env, &output.writer, true),
    );
}

fn testRunGit(
    env: *const std.process.Environ.Map,
    out: anytype,
    argv: []const []const u8,
) !void {
    const res = try runCapture(std.testing.allocator, std.testing.io, null, env, out, argv, 4096);
    std.testing.allocator.free(res);
}

fn testSetupMirror(
    tmp: *std.testing.TmpDir,
    tmp_path: []const u8,
    sub_name: []const u8,
    env: *std.process.Environ.Map,
    out: anytype,
) !struct { mirror: []u8, sha: []u8 } {
    try isolateConfig(env);
    try env.put("PATH", std.testing.environ.getPosix("PATH") orelse return error.MissingPath);
    const mirror = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, sub_name });
    errdefer std.testing.allocator.free(mirror);
    try tmp.dir.createDir(std.testing.io, sub_name, .default_dir);
    try testRunGit(env, out, &.{ "git", "-C", mirror, "init", "--quiet" });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "config", "user.name", "Test" });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "config", "user.email", "t@e.c" });
    const file_rel = try std.fmt.allocPrint(std.testing.allocator, "{s}/a.zig", .{sub_name});
    defer std.testing.allocator.free(file_rel);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = file_rel,
        .data = "pub fn x() void {}\n",
    });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "add", "a.zig" });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "commit", "--quiet", "-m", "init" });
    const sha_raw = try runCapture(
        std.testing.allocator,
        std.testing.io,
        null,
        env,
        out,
        &.{ "git", "-C", mirror, "rev-parse", "HEAD" },
        revision_bytes_max,
    );
    defer std.testing.allocator.free(sha_raw);
    const sha = try std.testing.allocator.dupe(u8, std.mem.trim(u8, sha_raw, " \t\r\n"));
    return .{ .mirror = mirror, .sha = sha };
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
    try std.testing.expect(try isVerifiedCleanCheckout(
        std.testing.allocator,
        std.testing.io,
        &env,
        checkout.path,
        fixture.sha,
    ));

    try testRunGit(&env, &out.writer, &.{
        "git", "-C", checkout.path, "update-index", "--assume-unchanged", "a.zig",
    });
    const cached = try tmp.dir.openDir(std.testing.io, checkout.path, .{});
    defer cached.close(std.testing.io);
    try cached.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "changed\n" });
    const verify = isVerifiedCleanCheckout;
    const a = std.testing.allocator;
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
    var raw = std.process.Environ.Map.init(std.testing.allocator);
    defer raw.deinit();
    try raw.put("TIGER_STYLE_AUDITOR_DIR", relative);
    try raw.put("TMPDIR", tmp_path);
    var checkout = try acquireAuditorRevision(
        std.testing.allocator,
        std.testing.io,
        &raw,
        &env,
        &out.writer,
        true,
        fixture.sha,
    );
    defer checkout.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(checkout.temporary);
}
