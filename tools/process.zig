const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const SIG = posix.SIG;
const Child = std.process.Child;

var signal = std.atomic.Value(u32).init(0);
var parent: ?posix.pid_t = null;
const delivering: u32 = 1 << 31;

fn cancel(sig: SIG) callconv(.c) void {
    if (signal.cmpxchgStrong(0, @backingInt(sig), .monotonic, .monotonic)) |old| {
        if (old & delivering != 0) std.c._exit(1);
    }
}

fn reason() ?SIG {
    const raw = signal.load(.monotonic) & ~delivering;
    if (raw != 0) return @fromBackingInt(raw);
    if (parent) |expected| if (std.c.getppid() != expected) return .HUP;
    return null;
}

pub fn interrupted() !void {
    if (reason() != null) return error.Interrupted;
}

// After scratch removal (worker) or reap (launcher), nothing needs to
// defer termination. A signal either won before this handoff or exits
// even in a blocked write. Never publish after the former.
fn endDeferral() ?SIG {
    _ = signal.fetchOr(delivering, .monotonic);
    return reason();
}

pub fn finish() !void {
    if (endDeferral() != null) return error.Interrupted;
}

// An unlinked Git log can outlive scratch. Leave it on disk until cleanup.
var failure: ?struct { git: ?Text, status: Child.Term, log: ?Io.File } = null;

// The private worker pipe carries either a successful report or a diagnostic
// (exit 2). Only the launcher can block on an external reader after cleanup.
const diagnostic = 2;
const cancelled = 3;

// The caller already asked to stop. Try one small diagnostic on a
// receptive sink, including the driver's acknowledgment when available.
fn stopped(sig: SIG, detail: Text) u8 {
    // TOSTOP may suspend a background writer even after poll says writable.
    ignoreBackgroundStop();
    var fds = [_]posix.pollfd{.{ .fd = 2, .events = posix.POLL.OUT, .revents = 0 }};
    if ((posix.poll(&fds, 0) catch 0) != 0 and fds[0].revents & posix.POLL.OUT != 0) {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Benchmark stopped: SIG{t}\n{s}", .{ sig, detail[0..@min(448, detail.len)] }) catch unreachable;
        // Another writer can fill the pipe after poll. Bound this last
        // attempt without changing the caller's shared descriptor flags.
        // endDeferral has already made cancel exit immediately.
        posix.sigaction(.ALRM, &.{ .handler = .{ .handler = cancel }, .mask = posix.sigemptyset(), .flags = 0 }, null);
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .ALRM);
        posix.sigprocmask(SIG.UNBLOCK, &mask, null);
        _ = std.c.alarm(1);
        _ = std.c.write(2, msg.ptr, msg.len);
    }
    return 1;
}

fn ignoreBackgroundStop() void {
    posix.sigaction(.TTOU, &.{ .handler = .{ .handler = SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 }, null);
}

pub fn diagnose(io: Io, err: anyerror) u8 {
    const sig = endDeferral();
    defer if (failure) |f| if (f.log) |log| log.close(io);
    if (sig) |s| {
        // A worker can still acknowledge cancellation after launcher loss.
        var detail: [448]u8 = undefined;
        var msg = Io.Writer.fixed(&detail);
        writeFailure(io, &msg, err, true) catch return stopped(s, msg.buffered());
        _ = stopped(s, msg.buffered());
        return if (parent == null) 1 else cancelled;
    }
    if (parent == null) {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        return 1;
    }
    var buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    writeFailure(io, &out.interface, err, false) catch return 1;
    return diagnostic;
}

// A kernel can report signals with no Zig enum name.
pub fn describe(status: Child.Term, buf: *[64]u8) Text {
    return switch (status) {
        .signal, .stopped => |sig| blk: {
            const prefix = if (status == .stopped) "stopped by " else "";
            if (std.enums.tagName(SIG, sig)) |name|
                break :blk std.fmt.bufPrint(buf, "{s}SIG{s}", .{ prefix, name });
            break :blk std.fmt.bufPrint(buf, "{s}signal {d}", .{ prefix, @backingInt(sig) });
        },
        else => std.fmt.bufPrint(buf, "{f}", .{status}),
    } catch unreachable;
}

fn writeFailure(io: Io, out: *Io.Writer, err: anyerror, stopping: bool) !void {
    if (failure) |f| {
        var buf: [64]u8 = undefined;
        if (f.git) |name| {
            try out.print("git {s} {s}: ", .{ name, describe(f.status, &buf) });
            const log = f.log.?;
            if (stopping) {
                // A helper acknowledges shutdown at the end of the log.
                var tail: [320]u8 = undefined;
                const offset = (try log.length(io)) -| tail.len;
                const n = try log.readPositionalAll(io, &tail, offset);
                try out.writeAll(tail[0..n]);
            } else {
                var reader = log.reader(io, &.{});
                _ = try reader.interface.streamRemaining(out);
            }
        } else switch (f.status) {
            .exited => |code| try out.print("Benchmark stopped: {d}\n", .{code}),
            else => |status| try out.print("Benchmark stopped: {s}\n", .{describe(status, &buf)}),
        }
    }
    try out.print("error: {s}\n", .{@errorName(err)});
    if (!stopping) try out.flush();
}

// Reserve closed stdin and stderr before spawn allocates its pipe. Neither
// endpoint may double as an inherited standard stream. We need real stdout.
fn reserveStreams() !void {
    // open returns the lowest free descriptor. Only stdin needs a second open.
    for (0..2) |_| {
        const fd = try posix.openatZ(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR }, 0);
        switch (fd) {
            0 => continue,
            1 => return error.ClosedOutput,
            2 => return,
            else => {
                _ = std.c.close(fd);
                return;
            },
        }
    }
    return error.UnstableStreams;
}

/// The worker owns both scratch and the build. Even if the invoking process
/// dies without running any handlers, its worker can still clean up.
/// Return the launcher's exit code, or null to run the worker.
pub fn begin(init: std.process.Init) !?u8 {
    const mask = posix.sigemptyset();
    posix.sigaction(.CHLD, &.{ .handler = .{ .handler = SIG.DFL }, .mask = mask, .flags = 0 }, null);
    // A launcher can leave these signals blocked across exec. The driver
    // must also be able to receive TERM during its graceful shutdown.
    var managed = mask;
    for ([_]SIG{ .HUP, .INT, .QUIT, .TERM }) |sig| {
        if (sig == .HUP) {
            // nohup requests an ignored disposition, unlike a blocked HUP.
            var action: posix.Sigaction = undefined;
            posix.sigaction(sig, null, &action);
            if (action.handler.handler == SIG.IGN) continue;
        }
        posix.sigaction(sig, &.{ .handler = .{ .handler = cancel }, .mask = mask, .flags = 0 }, null);
        posix.sigaddset(&managed, sig);
    }
    posix.sigprocmask(SIG.UNBLOCK, &managed, null);

    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--worker")) {
        parent = try std.fmt.parseInt(posix.pid_t, args[2], 10);
        // Only this single-command worker can inherit orphaned helpers.
        if (@import("builtin").os.tag == .linux)
            _ = try posix.prctl(.SET_CHILD_SUBREAPER, .{ 1, 0, 0, 0 });
        // The driver inherits live stderr in a separate process group.
        // TOSTOP on the controlling terminal must not suspend its writes.
        ignoreBackgroundStop();
        try interrupted();
        return null;
    }
    if (args.len != 1) return error.UnexpectedArgument;
    try reserveStreams();
    const exe = try std.process.executablePathAlloc(init.io, arena);
    const id = try std.fmt.allocPrint(arena, "{d}", .{std.c.getpid()});
    const io = init.io;
    var worker = try std.process.spawn(io, .{ .argv = &.{ exe, "--worker", id }, .stdout = .pipe });
    defer {
        if (worker.stdout) |pipe| {
            pipe.close(io);
            worker.stdout = null;
        }
        worker.kill(io);
    }

    // Drain reports larger than a pipe while supervising even a silent build.
    // Only the launcher commits a successful sample to the caller's stdout.
    var buffer: Io.File.MultiReader.Buffer(1) = undefined;
    var report: Io.File.MultiReader = undefined;
    report.init(arena, io, buffer.toStreams(), &.{worker.stdout.?});
    defer report.deinit();
    var forwarded = false;
    while (true) {
        if (!forwarded) if (reason()) |sig| {
            try send(worker.id.?, sig);
            forwarded = true;
        };
        report.fill(4096, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.EndOfStream => break,
            else => return err,
        };
    }
    try report.checkAnyError();
    const status = try worker.wait(io);
    if (status == .exited and status.exited == cancelled) return 1;
    const bytes = report.reader(0).buffered();
    const failed_report = status == .exited and status.exited == diagnostic;
    if (endDeferral()) |sig| return stopped(sig, if (failed_report) bytes else "");
    if (failed_report) {
        try Io.File.stderr().writeStreamingAll(io, bytes);
        return 1;
    }
    if (!status.success()) return error.MeasurementFailed;
    try Io.File.stdout().writeStreamingAll(io, bytes);
    return 0;
}

// POSIX waitid(P_PID, ..., WEXITED | WNOHANG | WNOWAIT) observes death
// without releasing the group leader's PID. This keeps the group address
// ours until every remaining worker is signaled, even if it closed stdout.
extern "c" fn waitid(kind: c_int, id: posix.pid_t, info: *posix.siginfo_t, flags: c_int) c_int;
const wait_flags = switch (@import("builtin").os.tag) {
    .macos => 4 | posix.W.NOHANG | 0x20,
    .linux => posix.W.EXITED | posix.W.NOHANG | posix.W.NOWAIT,
    else => @compileError("benchmark process groups require macOS or Linux"),
};

fn send(pid: posix.pid_t, sig: SIG) !void {
    posix.kill(pid, sig) catch |err| switch (err) {
        error.ProcessNotFound => {},
        // On Darwin, a group containing only the unreaped driver has
        // no live target. The same call succeeds with a worker present.
        error.PermissionDenied => if (pid > 0 or @import("builtin").os.tag != .macos) return err,
        else => return err,
    };
}

fn observe(io: Io, pid: posix.pid_t) !void {
    var stopping: ?Io.Timestamp = null;
    var delay_ms: u32 = 1;
    while (true) {
        var info: posix.siginfo_t = undefined;
        info.signo = @fromBackingInt(0);
        switch (posix.errno(waitid(1, pid, &info, wait_flags))) {
            // Darwin also reports stops. Only CLD_EXITED, CLD_KILLED
            // and CLD_DUMPED mean the group leader has died.
            .SUCCESS => if (info.signo == .CHLD and info.code >= 1 and info.code <= 3) break,
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
        if (stopping) |started| {
            if (started.durationTo(.now(io, .awake)).toMilliseconds() >= 2000) break;
        } else if (reason() != null) {
            try send(-pid, .TERM);
            stopping = .now(io, .awake);
        }
        try io.sleep(.fromMilliseconds(delay_ms), .awake);
        delay_ms = @min(20, delay_ms * 2);
    }
}

fn wait(io: Io, child: *Child) !Child.Term {
    const pid = child.id.?;
    const observed = observe(io, pid);
    // Signal while the leader still pins its PID, including on errors.
    const killed = send(-pid, .KILL);
    const status = try child.wait(io);
    if (@import("builtin").os.tag == .linux) {
        // Subreaping closes the gap between requesting death and the
        // kernel actually releasing descendants' open files.
        while (true) {
            const rc = std.c.waitpid(-1, null, 0);
            switch (posix.errno(rc)) {
                .SUCCESS, .INTR => continue,
                .CHILD => break,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    } else {
        // Darwin reaps orphans itself. Observe group absence without
        // sending any further signal to a potentially reused PID.
        while (true) {
            posix.kill(-pid, @fromBackingInt(0)) catch |err| switch (err) {
                error.ProcessNotFound => break,
                error.PermissionDenied => {},
                else => return err,
            };
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
    try killed;
    try observed;
    return status;
}

const Text = []const u8;

// Unlink before spawn. A descendant retaining the descriptor cannot keep
// the parent waiting for EOF after the group leader exits.
fn capture(arena: std.mem.Allocator, io: Io, scratch: Text, name: Text) !Io.File {
    const path = try std.fs.path.join(arena, &.{ scratch, name });
    const output = try Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .read = true });
    errdefer output.close(io);
    try Io.Dir.deleteFileAbsolute(io, path);
    return output;
}

pub const Command = struct {
    argv: []const Text,
    cwd: Child.Cwd,
    env: *const std.process.Environ.Map,
};

// Every benchmark command, including both Git scans, belongs to the
// worker. Zig streams diagnostics live. Git warnings invalidate a scan.
pub fn run(arena: std.mem.Allocator, io: Io, scratch: Text, cmd: Command, git: ?Text) !Text {
    try interrupted();
    const output = try capture(arena, io, scratch, "stdout");
    defer output.close(io);
    var log = if (git != null) try capture(arena, io, scratch, "stderr") else null;
    defer if (log) |file| file.close(io);
    var driver = try std.process.spawn(io, .{
        .argv = cmd.argv,
        .environ_map = cmd.env,
        .cwd = cmd.cwd,
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = if (log) |file| .{ .file = file } else .inherit,
    });
    defer driver.kill(io);
    const status = try wait(io, &driver);
    // A failed command's stdout is never a sample. Even a successful
    // Git command can warn that it skipped an unreadable directory.
    if (!status.success() or reason() != null or (log != null and try log.?.length(io) != 0)) {
        failure = .{ .git = git, .status = status, .log = log };
        log = null;
        try interrupted();
        return if (git != null) error.GitFailed else error.BuildFailed;
    }
    var reader = output.reader(io, &.{});
    return reader.interface.allocRemaining(arena, if (git == null) .limited(1 << 20) else .unlimited);
}

pub fn zig(arena: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, cwd: Text, argv: []const Text) !Text {
    return run(arena, io, env.get("TMPDIR").?, .{ .env = env, .cwd = .{ .path = cwd }, .argv = argv }, null);
}
