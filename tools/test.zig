const std = @import("std");
const Repo = @import("fixture.zig");
const paths = Repo.paths;
const posix = std.posix;
const io = std.testing.io;
const expect = std.testing.expect;
const Dir = std.Io.Dir;
const Text = []const u8;

fn contains(s: Text, word: Text) bool {
    return std.mem.find(u8, s, word) != null;
}

// The driver holds stderr open for five seconds unless the worker escalates.
// Keep delivering TERM to our own job until it closes the output pipe.
fn repeatStop(cli: *std.process.Child) !void {
    try io.sleep(.fromMilliseconds(100), .awake);
    const start = std.Io.Timestamp.now(io, .awake);
    var fds = [_]posix.pollfd{.{
        .fd = cli.stdout.?.handle,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    while (try posix.poll(&fds, 4) == 0) {
        if (start.durationTo(.now(io, .awake)).toMilliseconds() >= 4000)
            return error.ShutdownStalled;
        posix.kill(-cli.id.?, .TERM) catch |err| switch (err) {
            error.ProcessNotFound, error.PermissionDenied => break,
            else => return err,
        };
    }
}

// Drive the compiled CLI. Trigger interruptions only once the driver is ready.
// The driver's stderr stays open even if a surviving worker closes stdout.
fn run(repo: *Repo, mode: Text, signal: ?posix.SIG, evidence: Text) !void {
    try repo.env.put("PRAXIS_TEST", mode);
    const exe = try Dir.cwd().realPathFileAlloc(io, paths.measure, repo.arena);
    const repeat = std.mem.eql(u8, mode, "repeat");
    var cli = try std.process.spawn(io, .{
        .argv = if (signal != null or std.mem.eql(u8, mode, "ignored"))
            &.{ try Dir.cwd().realPathFileAlloc(io, paths.driver, repo.arena), "masked", exe }
        else
            &.{exe},
        .cwd = .{ .dir = repo.dir },
        .environ_map = &repo.env,
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer cli.kill(io);
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var streams: std.Io.File.MultiReader = undefined;
    streams.init(repo.arena, io, buffer.toStreams(), &.{ cli.stdout.?, cli.stderr.? });
    defer streams.deinit();
    const deadline: std.Io.Timeout = .{ .deadline = .fromNow(io, .{
        .clock = .awake,
        .raw = .fromSeconds(20),
    }) };
    var pending = signal;
    if (repo.env.get("PRAXIS_GIT_CALLS")) |calls| {
        while ((try Dir.cwd().statFile(io, calls, .{})).size == 0) {
            if (deadline.deadline.durationFromNow(io).raw.nanoseconds <= 0)
                return error.GitNotReady;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        if (repeat) try repeatStop(&cli) else try posix.kill(cli.id.?, pending.?);
        pending = null;
    }
    const err = streams.reader(1);
    while (streams.fill(256, deadline)) |_| {
        if (pending != null and contains(err.buffered(), "driver ready")) {
            try posix.kill(cli.id.?, pending.?);
            pending = null;
        }
    } else |e| if (e != error.EndOfStream) return e;
    try streams.checkAnyError();
    const term = try cli.wait(io);
    const log = err.buffered();
    errdefer std.debug.print("mode={s} signal={?t} {f}\n{s}\n", .{
        mode,
        signal,
        term,
        log[0..@min(log.len, 4096)],
    });
    try expect(streams.reader(0).buffered().len == 0);
    try expect(pending == null and contains(log, evidence));
    const delivery = std.mem.eql(u8, mode, "diagnostic");
    if (signal == .KILL or (delivery and (signal == .INT or signal == .QUIT))) {
        try expect(term == .signal and term.signal == signal.?);
    } else try expect(term == .exited and term.exited != 0);
    try expectDiagnostics(mode, signal, log);
    var scratch = try Dir.cwd().openDir(io, repo.env.get("PRAXIS_SCRATCH").?, .{ .iterate = true });
    defer scratch.close(io);
    var it = scratch.iterate();
    try expect(try it.next(io) == null);
}

fn expectDiagnostics(mode: Text, signal: ?posix.SIG, log: Text) !void {
    if (std.mem.eql(u8, mode, "diagnostic")) {
        try expect(contains(log, "end of diagnostic") == (signal == null));
    } else if (signal != null) try expect(contains(log, "driver received TERM"));
    if (std.mem.eql(u8, mode, "git")) {
        try expect(log.len <= 512);
        try expect(contains(log, "git rev-parse "));
    }
    if (std.mem.eql(u8, mode, "oversize-diagnostic")) {
        try expect(log.len < 1024);
        try expect(contains(log, "diagnostic truncated"));
        try expect(contains(log, "end of oversized diagnostic"));
    }
    if (std.mem.eql(u8, mode, "closed") or std.mem.eql(u8, mode, "open")) {
        try expect(contains(log, "worker ready") and !contains(log, "worker escaped"));
    }
}

fn prepareFixture(repo: *Repo, tmp: Dir) !void {
    try repo.dir.createDirPath(io, "tools");
    try repo.dir.createDirPath(io, "test/reference");
    const source = try Repo.source();
    defer source.close(io);
    for (@import("measure.zig").inputs) |file| {
        // The fixture edits its private copy even when the source is read-only.
        const copy = @import("environment.zig").copyPrivate;
        try copy(io, source, file, repo.dir, file, .fromMode(0o600));
    }
    try repo.git(&.{ "add", "." });
    try repo.commit();
    try repo.dir.createDirPath(io, ".git/info");
    try repo.dir.writeFile(io, .{ .sub_path = ".git/info/exclude", .data = "ignored.zig\n" });
    try repo.dir.writeFile(io, .{ .sub_path = "ignored.zig", .data = "" });

    // The caller chooses the compiler. Cancelling current/.. lexically loses it.
    try tmp.createDirPath(io, "bin/lib");
    try tmp.symLink(io, "bin/lib", "current", .{});
    const driver = try Dir.cwd().realPathFileAlloc(io, paths.driver, repo.arena);
    try tmp.symLink(io, driver, "bin/zig", .{});
    try tmp.symLink(io, repo.git_tool.exe, "git", .{});
    // Splitting an anchored PATH at the colon in work:sample finds this decoy.
    try tmp.createDirPath(io, "work");
    try tmp.symLink(io, "../bin/zig", "work/git", .{});
    // A selected Git wrapper may still need the caller's interpreter path.
    const path = repo.git_tool.env.get("PATH").?;
    try repo.env.put("PATH", try std.mem.concat(repo.arena, u8, &.{ "../current/..:..:", path }));
}

fn oversizedGit(repo: *Repo) !void {
    try run(repo, "oversize", null, "StreamTooLong");
    // The plain verifier runs in this process, outside the fixture's relative PATH.
    const git = try std.fs.path.join(repo.arena, &.{ repo.root, "bin", "git" });
    const gitCommand = @import("reference_process.zig").git;
    try std.testing.expectError(error.StreamTooLong, gitCommand(repo.arena, io, .{
        .argv = &.{ git, "rev-parse" },
        .cwd = .{ .dir = repo.dir },
        .env = &repo.env,
        .limit = 0,
    }, "rev-parse"));
    try run(repo, "oversize-diagnostic", null, "git rev-parse exited with code 79:");
}

test "Git requires waitable status and complete output without collecting sibling processes" {
    const process = @import("reference_process.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    const driver = try Dir.cwd().realPathFileAlloc(io, paths.driver, a);
    try tmp.dir.symLink(io, driver, "git", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const git = try std.fs.path.join(a, &.{ root, "git" });
    var env = std.process.Environ.Map.init(a);
    try env.put("PRAXIS_TEST", "forward");
    const cmd = @import("checkout.zig").Query{
        .argv = &.{ git, "rev-parse" },
        .env = &env,
        .cwd = .{ .dir = tmp.dir },
        .limit = 4096,
    };
    var previous: posix.Sigaction = undefined;
    posix.sigaction(.CHLD, &.{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, &previous);
    defer posix.sigaction(.CHLD, &previous, null);
    try std.testing.expectError(error.GitFailed, process.git(a, io, cmd, "rev-parse"));
    const measure_git = @import("measure_process.zig").git;
    var sibling = try std.process.spawn(io, .{
        .argv = &.{ driver, "forward" },
        .environ_map = &env,
        .stderr = .ignore,
    });
    defer sibling.kill(io);
    try std.testing.expectError(error.GitFailed, measure_git(a, io, cmd, "rev-parse"));
    try expect((try sibling.wait(io)).success());
    const foreground = @import("audit_process.zig").foreground;
    const warning = try foreground(a, io, cmd, 13);
    try expect(warning.term.success());
    try std.testing.expectEqualStrings("late warning\n", warning.stderr);
    try std.testing.expectError(error.StreamTooLong, foreground(a, io, cmd, 12));
    try env.put("PRAXIS_TEST", "linger");
    const incomplete = error.IncompleteCommandOutput;
    try std.testing.expectError(incomplete, process.git(a, io, cmd, "rev-parse"));
}

test "audit drains failed commands through exit and keeps the diagnostic tail" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    const driver = try Dir.cwd().realPathFileAlloc(io, paths.driver, a);
    try tmp.dir.symLink(io, driver, "git", .{});
    var env = std.process.Environ.Map.init(a);
    const failed = "git rev-parse exited with code 78: failed scan";
    const stopped = "TigerStyle stopped: SIGTERM";
    const exit = "git rev-parse exited with code 73: ";
    const cases = [_]struct { mode: Text, code: u8, reason: Text, detail: Text }{
        .{ .mode = "oversize-failure", .code = 2, .reason = "StreamTooLong", .detail = failed },
        .{
            .mode = "oversize-stall",
            .code = 2,
            .reason = "StreamTooLong",
            .detail = "git rev-parse SIGKILL: failed scan",
        },
        .{
            .mode = "oversize-diagnostic",
            .code = 2,
            .reason = "StreamTooLong",
            .detail = "git rev-parse exited with code 79: [diagnostic truncated]",
        },
        .{
            .mode = "linger-failure",
            .code = 2,
            .reason = "IncompleteCommandOutput",
            .detail = failed,
        },
        .{
            .mode = "stop-audit",
            .code = 1,
            .reason = "TigerStyle stopped: SIGQUIT",
            .detail = "git rev-parse exited with code 1: driver received TERM",
        },
        .{ .mode = "ignored-audit", .code = 0, .reason = "", .detail = "" },
        .{ .mode = "early-audit", .code = 1, .reason = stopped, .detail = exit },
        .{ .mode = "late-audit", .code = 1, .reason = stopped, .detail = exit },
    };
    for (cases) |case| {
        try env.put("PRAXIS_TEST", case.mode);
        const result = try std.process.run(a, io, .{
            .argv = &.{ driver, "audit", "./git" },
            .cwd = .{ .dir = tmp.dir },
            .environ_map = &env,
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } },
        });
        errdefer std.debug.print("{s}: {f}\n{s}\n", .{ case.mode, result.term, result.stderr });
        try expect(result.term == .exited and result.term.exited == case.code);
        try expect(result.stdout.len == 0);
        try expect(contains(result.stderr, case.reason));
        try expect(contains(result.stderr, case.detail));
        if (std.mem.eql(u8, case.mode, "oversize-diagnostic"))
            try expect(contains(result.stderr, "end of oversized diagnostic"));
        if (case.code == 0) try expect(result.stderr.len == 0);
        if (std.mem.eql(u8, case.mode, "late-audit") or std.mem.eql(u8, case.mode, "early-audit")) {
            const tail: [317]u8 = @splat('x');
            const end = tail ++ "end\ncleanup error: AccessDenied\n";
            try expect(std.mem.endsWith(u8, result.stderr, end));
        }
    }
}

test "private measurement releases its build, workers and scratch on every failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    var repo = try Repo.init(a, tmp.dir);
    defer repo.dir.close(io);
    try prepareFixture(&repo, tmp.dir);
    try tmp.dir.createDirPath(io, "scratch");
    const scratch = try tmp.dir.realPathFileAlloc(io, "scratch", a);
    try repo.env.put("PRAXIS_SCRATCH", scratch);
    try repo.dir.createDirPath(io, ".git/cache");
    const cache = try repo.dir.realPathFileAlloc(io, ".git/cache", a);
    const alias = try std.mem.concat(a, u8, &.{ "/System/Volumes/Data", cache });
    const inside = if (Dir.accessAbsolute(io, alias, .{})) |_| alias else |_| cache;
    try repo.env.put("TMPDIR", inside);
    try run(&repo, "exit", null, "TemporaryDirectoryInsideCheckout");
    try repo.env.put("TMPDIR", scratch);
    try repo.env.put("ZIG_GLOBAL_CACHE_DIR", "zig-cache");
    try run(&repo, "exit", null, "Benchmark stopped: 73");
    try std.testing.expectError(error.FileNotFound, repo.dir.access(io, "zig-cache", .{}));
    try repo.env.put("ZIG_GLOBAL_CACHE_DIR", inside);
    try repo.env.put("ZIG_LOCAL_CACHE_DIR", cache);
    try repo.env.put("ZIG_LOCAL_PKG_DIR", cache);
    try run(&repo, "exit", null, "Benchmark stopped: 73");
    try run(&repo, "empty", null, "driver ready");
    try run(&repo, "oversize", null, "StreamTooLong");
    try run(&repo, "oversize-failure", null, "Benchmark stopped: 73");
    if (@import("builtin").os.tag == .linux)
        try run(&repo, "realtime", null, "Benchmark stopped: signal 40");
    for ([_]posix.SIG{ .HUP, .INT, .QUIT, .TERM, .KILL }) |signal| {
        const reason = if (signal == .KILL)
            "driver received TERM"
        else
            try std.fmt.allocPrint(a, "Benchmark stopped: SIG{t}", .{signal});
        try run(&repo, "wait", signal, reason);
    }
    for ([_]Text{ "open", "closed" }) |mode|
        try run(&repo, mode, null, "Benchmark stopped: SIGTERM");

    // Stop the very first Git query, before the compiler can be launched.
    try tmp.dir.symLink(io, "zig", "bin/git", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "calls", .data = "" });
    try repo.env.put("PRAXIS_GIT_CALLS", try tmp.dir.realPathFileAlloc(io, "calls", a));
    try run(&repo, "git", .INT, "Benchmark stopped: SIGINT");
    const calls = try tmp.dir.readFileAlloc(io, "calls", a, .limited(2));
    try std.testing.expectEqualStrings("G", calls);
    try tmp.dir.writeFile(io, .{ .sub_path = "calls", .data = "" });
    try run(&repo, "repeat", .TERM, "git rev-parse SIGKILL");
    _ = repo.env.swapRemove("PRAXIS_GIT_CALLS");
    try run(&repo, "forward", null, "git rev-parse exited with code 0: late warning");
    try run(&repo, "linger", null, "IncompleteCommandOutput");
    try run(&repo, "warning", null, "git rev-parse exited with code 0: skipped directory");
    try oversizedGit(&repo);
    // Git's stderr is captured. Its first byte reaches us only when the
    // command is gone and the CLI is delivering more than a pipe can hold.
    try run(&repo, "diagnostic", null, "driver ready");
    for ([_]posix.SIG{ .TERM, .INT, .QUIT }) |signal|
        try run(&repo, "diagnostic", signal, "driver ready");
    try tmp.dir.deleteFile(io, "bin/git");
    try checkRunnerInputs(&repo);
}

fn checkRunnerInputs(repo: *Repo) !void {
    try repo.dir.writeFile(io, .{ .sub_path = "tools/audit_process.zig", .data = "changed" });
    try repo.dir.writeFile(io, .{ .sub_path = "tools/reference_process.zig", .data = "changed" });
    try repo.git(&.{ "add", "tools/audit_process.zig", "tools/reference_process.zig" });
    try repo.commit();
    try run(repo, "ignored", null, "Benchmark stopped: 73");
    try repo.dir.writeFile(io, .{
        .sub_path = "tools/measure_process.zig",
        .data = "// different process runner\n",
    });
    try repo.git(&.{ "add", "tools/measure_process.zig" });
    try repo.commit();
    try run(repo, "exit", null, "RebuildMeasurementTool");
}

comptime {
    _ = @import("reference.zig");
    _ = @import("checkout_test.zig");
    _ = @import("machine.zig");
}
