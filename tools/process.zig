const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const SIG = posix.SIG;
const Child = std.process.Child;

const Signal = std.atomic.Value(u32);
var local_signal = Signal.init(0);
var signal = &local_signal;
var parent: ?posix.pid_t = null;
var job_interrupt: ?SIG = null;
var audit: ?*Io.Writer = null;
var notice_buffer: [448]u8 = undefined;
var notice = Io.Writer.fixed(&notice_buffer);
var cleanup_failure: ?struct { err: anyerror, scratch: ?Text = null } = null;
const cleanup_message = "failed to remove {s}: {s}\n";
const delivering: u32 = 1 << 31;
const managed_signals = [_]SIG{ .HUP, .INT, .QUIT, .TERM };

fn cancel(sig: SIG) callconv(.c) void {
    if (signal.cmpxchgStrong(0, @backingInt(sig), .monotonic, .monotonic)) |old| {
        if (old & delivering == 0) return;
        if (builtin.link_libc) std.c._exit(1);
        std.os.linux.exit_group(1);
    }
}

fn reason() ?SIG {
    const raw = signal.load(.monotonic) & ~delivering;
    if (raw != 0) return @fromBackingInt(raw);
    if (parent) |expected| if (posix.getppid() != expected) return .HUP;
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
    if (endDeferral()) |sig| {
        if (audit) |writer| {
            const log = writer.buffered();
            const detail = if (notice.end != 0) notice.buffered() else log[log.len -| 448..];
            _ = stopped(sig, detail);
            if (job_interrupt == sig) {
                setHandler(sig, SIG.DFL);
                try send(0, sig);
                var mask = posix.sigemptyset();
                posix.sigaddset(&mask, sig);
                posix.sigprocmask(SIG.UNBLOCK, &mask, null);
            }
        }
        return error.Interrupted;
    }
    if (cleanup_failure) |problem| return problem.err;
}

var failure: ?struct { git: ?Text, status: Child.Term, log: Text, truncated: bool } = null;

// The private worker pipe carries either a successful report or a diagnostic
// (exit 2). Only the launcher can block on an external reader after cleanup.
const diagnostic = 2;
const cancelled = 3;

// The caller already asked to stop. Try one small diagnostic on a
// receptive sink, including the driver's acknowledgment when available.
fn stopped(sig: SIG, detail: Text) u8 {
    // TOSTOP may suspend a background writer even after poll says writable.
    setHandler(.TTOU, SIG.IGN);
    var fds = [_]posix.pollfd{.{ .fd = 2, .events = posix.POLL.OUT, .revents = 0 }};
    if ((posix.poll(&fds, 0) catch 0) != 0 and fds[0].revents & posix.POLL.OUT != 0) {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s} stopped: SIG{t}\n{s}", .{
            if (audit != null) "TigerStyle" else "Benchmark", sig, detail[0..@min(448, detail.len)],
        }) catch return 1;
        // Another writer can fill the pipe after poll. Bound this last
        // attempt without changing the caller's shared descriptor flags.
        // endDeferral has already made cancel exit immediately.
        setHandler(.ALRM, cancel);
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .ALRM);
        posix.sigprocmask(SIG.UNBLOCK, &mask, null);
        if (builtin.link_libc) {
            _ = std.c.alarm(1);
        } else {
            const linux = std.os.linux;
            if (linux.setitimer(@backingInt(linux.ITIMER.REAL), &.{
                .it_interval = .{ .sec = 0, .nsec = 0 },
                .it_value = .{ .sec = 1, .nsec = 0 },
            }, null) != 0) return 1;
        }
        _ = posix.system.write(2, msg.ptr, msg.len);
    }
    return 1;
}

fn setHandler(sig: SIG, handler: ?posix.Sigaction.handler_fn) void {
    posix.sigaction(sig, &.{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);
}

// Let a failed snapshot write report EFBIG and unwind. A caught disposition
// resets on exec, so command failures stay visible in the child status.
fn untilExec(_: SIG) callconv(.c) void {}

pub fn diagnose(io: Io, err: anyerror) u8 {
    const sig = endDeferral();
    writeFailure(&notice, err, true) catch {
        if (sig) |s| return stopped(s, notice.buffered());
    };
    if (sig) |s| {
        // A worker can still acknowledge cancellation after launcher loss.
        _ = stopped(s, notice.buffered());
        return if (parent == null) 1 else cancelled;
    }
    if (parent == null) {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        return 1;
    }
    var buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    out.interface.writeInt(u16, @intCast(notice.end), .little) catch return 1;
    out.interface.writeAll(notice.buffered()) catch return 1;
    writeFailure(&out.interface, err, false) catch return 1;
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
    } catch "process status too long";
}

fn writeFailure(out: *Io.Writer, err: anyerror, stopping: bool) !void {
    if (failure) |f| {
        var buf: [64]u8 = undefined;
        if (f.git) |name| {
            try out.print("git {s} {s}: ", .{ name, describe(f.status, &buf) });
            if (f.truncated and !stopping) try out.writeAll("[diagnostic truncated] ");
            // A helper acknowledges shutdown at the end of the log.
            try out.writeAll(if (stopping) f.log[f.log.len -| tail_bytes..] else f.log);
        } else switch (f.status) {
            .exited => |code| try out.print("Benchmark stopped: {d}\n", .{code}),
            else => |status| try out.print("Benchmark stopped: {s}\n", .{describe(status, &buf)}),
        }
    }
    try out.print("error: {s}\n", .{@errorName(err)});
    if (cleanup_failure) |problem| {
        if (problem.scratch) |path| try writeCleanup(out, path, problem.err, stopping);
    }
    if (!stopping) try out.flush();
}

fn writeCleanup(out: *Io.Writer, path: Text, err: anyerror, stopping: bool) !void {
    const args = .{ path, @errorName(err) };
    if (stopping and std.fmt.count(cleanup_message, args) > out.unusedCapacityLen()) {
        try out.print("cleanup error: {s}\n", .{@errorName(err)});
    } else {
        try out.print(cleanup_message, args);
    }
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
                _ = posix.system.close(fd);
                return;
            },
        }
    }
    return error.UnstableStreams;
}

fn manageSignals() void {
    setHandler(.CHLD, SIG.DFL);
    // A launcher can leave these signals blocked across exec. The driver
    // must also be able to receive TERM during its graceful shutdown.
    var managed = posix.sigemptyset();
    for (managed_signals) |sig| {
        if (sig == .HUP) {
            // nohup requests an ignored disposition, unlike a blocked HUP.
            var action: posix.Sigaction = undefined;
            posix.sigaction(sig, null, &action);
            if (action.handler.handler == SIG.IGN) continue;
        }
        setHandler(sig, cancel);
        posix.sigaddset(&managed, sig);
    }
    posix.sigprocmask(SIG.UNBLOCK, &managed, null);
}

// Defers can still owe other cleanup. Delay external I/O until all have run.
pub fn cleanupFailed(path: Text, err: anyerror) void {
    if (parent != null) {
        cleanup_failure = .{ .err = err, .scratch = path };
        return;
    }
    const args = .{ path, @errorName(err) };
    const writer = audit orelse return std.debug.print(cleanup_message, args);
    const primary = notice.end;
    writeCleanup(&notice, path, err, true) catch {
        notice.end = primary;
    };
    cleanup_failure = .{ .err = err };
    writer.print(cleanup_message, args) catch |failure_err| {
        cleanup_failure = .{ .err = failure_err };
    };
}

pub fn beginAudit(stderr: *Io.Writer) !void {
    manageSignals();
    try reserveStreams();
    try beginWorker(null);
    setHandler(.TTIN, SIG.IGN);
    setHandler(.CONT, Terminal.onContinue);
    var mask = posix.sigemptyset();
    for ([_]SIG{ .CONT, .TTIN, .TTOU }) |sig| posix.sigaddset(&mask, sig);
    posix.sigprocmask(SIG.UNBLOCK, &mask, null);
    audit = stderr;
}

fn beginWorker(caller: ?posix.pid_t) !void {
    parent = caller;
    setHandler(.XFSZ, untilExec);
    // Only this single-command worker can inherit orphaned helpers.
    if (@import("builtin").os.tag == .linux) {
        _ = try posix.prctl(.SET_CHILD_SUBREAPER, .{ 1, 0, 0, 0 });
    } else {
        // Establish that group membership is observable before starting work.
        var members: [2]posix.pid_t = undefined;
        if (groupMembers(getpgrp(), &members) <= 0) return error.GroupUnavailable;
    }
    // The driver inherits live stderr in a separate process group.
    // TOSTOP on the controlling terminal must not suspend its writes.
    setHandler(.TTOU, SIG.IGN);
    try interrupted();
}

/// The worker owns both scratch and the build. Even if the invoking process
/// dies without running any handlers, its worker can still clean up.
/// Return the launcher's exit code, or null to run the worker.
pub fn begin(init: std.process.Init) !?u8 {
    manageSignals();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--worker")) {
        try beginWorker(try std.fmt.parseInt(posix.pid_t, args[2], 10));
        return null;
    }
    if (args.len != 1) return error.UnexpectedArgument;
    try reserveStreams();
    const exe = try std.process.executablePathAlloc(init.io, arena);
    const id = try std.fmt.allocPrint(arena, "{d}", .{std.c.getpid()});
    const io = init.io;
    var worker = try std.process.spawn(io, .{ .argv = &.{ exe, "--worker", id }, .stdout = .pipe });
    defer worker.kill(io);

    // Drain reports larger than a pipe while supervising even a silent build.
    // Only the launcher commits a successful sample to the caller's stdout.
    var report = Capture{ .arena = arena, .limit = 16 << 20 };
    report.takeStreams(&worker);
    defer report.close();
    var forwarded = false;
    while (report.pending()) {
        if (!forwarded) if (reason()) |sig| {
            try send(worker.id.?, sig);
            forwarded = true;
        };
        try report.drain(20);
    }
    const status = try worker.wait(io);
    if (status == .exited and status.exited == cancelled) return 1;
    if (report.overflow) return error.StreamTooLong;
    const bytes = report.out.items;
    if (status == .exited and status.exited == diagnostic) {
        if (bytes.len < 2) return error.MeasurementFailed;
        const size = std.mem.readInt(u16, bytes[0..2], .little);
        if (size > notice_buffer.len or size > bytes.len - 2) return error.MeasurementFailed;
        if (endDeferral()) |sig| return stopped(sig, bytes[2..][0..size]);
        try Io.File.stderr().writeStreamingAll(io, bytes[2..][size..]);
        return 1;
    }
    if (endDeferral()) |sig| return stopped(sig, "");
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

const Text = []const u8;
const tail_bytes = 320;
const log_bytes_max = 4 << 20;
const grace_ms = 2000;

// File capture can silently lose a Git warning at a write limit.
const Capture = struct {
    arena: std.mem.Allocator,
    limit: usize,
    fds: [2]posix.pollfd = undefined,
    out: std.ArrayList(u8) = .empty,
    log: std.ArrayList(u8) = .empty,
    stderr_limit: ?usize = null,
    truncated: bool = false,
    overflow: bool = false,
    stopping: bool = false,
    incomplete: bool = false,

    fn takeStreams(self: *Capture, child: *Child) void {
        self.fds = .{ take(&child.stdout), take(&child.stderr) };
    }

    fn take(file: *?Io.File) posix.pollfd {
        const fd = if (file.*) |f| f.handle else -1;
        file.* = null; // Child.wait must not discard queued bytes.
        return .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
    }

    fn close(self: *Capture) void {
        for (self.fds) |fd| if (fd.fd >= 0) {
            _ = posix.system.close(fd.fd);
        };
    }

    fn pending(self: *const Capture) bool {
        return self.fds[0].fd >= 0 or self.fds[1].fd >= 0;
    }

    // Shutdown consumes only the last part of Git's diagnostic. Keep
    // draining both pipes without allocating or retaining new stdout.
    fn appendTail(self: *Capture, bytes: Text) void {
        const suffix = bytes[bytes.len -| tail_bytes..];
        const log = self.log.items;
        const keep = log[log.len -| (tail_bytes - suffix.len)..];
        std.mem.copyForwards(u8, log[0..keep.len], keep);
        self.log.items.len = keep.len;
        self.log.appendSliceAssumeCapacity(suffix);
    }

    // Give each channel one read, even on hangup. A flood on either
    // channel must leave time for cancellation and waitid.
    fn drain(self: *Capture, timeout: i32) !void {
        // A retry inside posix.poll restarts the full timeout on every
        // signal, starving both cancellation and the shutdown deadline.
        const ready = posix.system.poll(&self.fds, self.fds.len, timeout);
        switch (posix.errno(ready)) {
            .SUCCESS => {},
            .INTR => return,
            .NOMEM => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
        if (ready == 0) {
            if (timeout == 0) return error.IncompleteCommandOutput;
            return;
        }
        for (&self.fds, 0..) |*fd, i| {
            if (fd.fd < 0 or fd.revents == 0) continue;
            var buf: [16384]u8 = undefined;
            const n = posix.system.read(fd.fd, &buf, buf.len);
            switch (posix.errno(n)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => |err| return posix.unexpectedErrno(err),
            }
            if (n == 0) {
                _ = posix.system.close(fd.fd);
                fd.fd = -1;
                continue;
            }
            const bytes = buf[0..@intCast(n)];
            try self.record(i, bytes);
        }
    }

    // Retention can end before drainage. Keep waiting for EOF and exit status.
    fn record(self: *Capture, channel: usize, bytes: Text) !void {
        if (channel == 1) {
            if (self.stopping or self.truncated) return self.appendTail(bytes);
            const limit = self.stderr_limit orelse log_bytes_max;
            if (bytes.len > limit - self.log.items.len) {
                self.truncated = true;
                return self.appendTail(bytes);
            }
            return self.log.appendSlice(self.arena, bytes);
        }
        if (self.stopping or self.overflow) return;
        if (bytes.len > self.limit - self.out.items.len) {
            self.overflow = true;
            return;
        }
        try self.out.appendSlice(self.arena, bytes);
    }
};

const State = enum { running, suspended, needs_terminal, exited };

fn state(pid: posix.pid_t, comptime job_control: bool) !State {
    const linux = std.os.linux;
    const on_linux = @import("builtin").os.tag == .linux;
    const stop_flag = if (on_linux) posix.W.STOPPED else 8;
    const flags = if (job_control) wait_flags | stop_flag else wait_flags;
    var info: if (on_linux) linux.siginfo_t else posix.siginfo_t = undefined;
    info.signo = @fromBackingInt(0);
    const result = if (on_linux)
        linux.errno(linux.waitid(.PID, pid, &info, flags, null))
    else
        posix.errno(waitid(1, pid, &info, flags));
    switch (result) {
        .SUCCESS => {},
        .INTR => return .running,
        else => |err| return posix.unexpectedErrno(err),
    }
    if (info.signo != .CHLD) return .running;
    if (info.code >= 1 and info.code <= 3) return .exited;
    if (job_control and info.code == 5) {
        const sig = if (on_linux) info.fields.common.second.sigchld.status else info.status;
        if (sig == @backingInt(SIG.TSTP)) return .suspended;
        if (sig == @backingInt(SIG.TTIN) or sig == @backingInt(SIG.TTOU)) return .needs_terminal;
    }
    return .running;
}

fn observe(
    io: Io,
    pid: posix.pid_t,
    capture: *Capture,
    group: ?posix.pid_t,
    terminal: ?Terminal,
) !void {
    var background = if (terminal) |tty| tty.background else false;
    var ending: ?Io.Timestamp = null;
    var delay_ms: i32 = 1;
    while (true) { // tiger: event-loop -- drain through driver exit and EOF or grace expiry.
        if (terminal) |tty| tty.forward();
        const exceeded = capture.stderr_limit != null and (capture.overflow or capture.truncated);
        if (exceeded and ending == null) ending = .now(io, .awake);
        // With no cancellation duty and both EOFs, a blocking wait is exact.
        if (group == null and !exceeded and !capture.pending()) return;
        if (group != null and !capture.stopping and reason() != null) {
            // No more commands will be launched. Protect the first reason
            // and its acknowledgment from subsequent foreground signals.
            var mask = posix.sigemptyset();
            for (managed_signals) |sig| posix.sigaddset(&mask, sig);
            posix.sigprocmask(SIG.BLOCK, &mask, null);
            capture.stopping = true;
            try send(-group.?, .TERM);
            ending = .now(io, .awake);
        }
        // The leader can exit while a helper is forwarding a warning.
        // EOF caused by killing that helper cannot establish a clean scan.
        const child = if (terminal != null) try state(pid, true) else try state(pid, false);
        const done = child == .exited;
        if (done) {
            if (!capture.pending()) return;
            if (ending == null) ending = .now(io, .awake);
        }
        if (ending) |started| {
            if (started.durationTo(.now(io, .awake)).toMilliseconds() >= grace_ms) {
                if (group == null and !done) try send(pid, .KILL);
                capture.incomplete = capture.pending();
                return;
            }
        }
        if (ending == null) {
            if (terminal) |tty| background = try tty.resumeJob(background, child);
        }
        try capture.drain(delay_ms);
        delay_ms = @min(20, delay_ms * 2);
    }
}

extern "c" fn getpgrp() posix.pid_t;
extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
extern "c" fn tcsetpgrp(fd: posix.fd_t, group: posix.pid_t) c_int;
extern "c" fn proc_listpgrppids(group: posix.pid_t, members: *[2]posix.pid_t, bytes: c_int) c_int;

const Terminal = struct {
    fd: posix.fd_t,
    caller: posix.pid_t,
    leader: posix.pid_t,
    relay: *align(std.heap.page_size_min) Signal,

    background: bool,

    var continued = std.atomic.Value(bool).init(false);

    fn onContinue(_: SIG) callconv(.c) void {
        continued.store(true, .monotonic);
    }

    const tty_flags = posix.O{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true };

    fn foregroundGroup(fd: posix.fd_t, target: ?posix.pid_t) !?posix.pid_t {
        const linux = std.os.linux;
        var group = target orelse 0;
        while (true) { // tiger: event-loop -- retry an interrupted terminal operation.
            const err = if (builtin.link_libc) blk: {
                if (target != null) break :blk posix.errno(tcsetpgrp(fd, group));
                group = tcgetpgrp(fd);
                break :blk posix.errno(group);
            } else if (target != null)
                linux.errno(linux.tcsetpgrp(fd, &group))
            else
                linux.errno(linux.tcgetpgrp(fd, &group));
            switch (err) {
                .SUCCESS => return group,
                .INTR => continue,
                .NOTTY, .NXIO => return null,
                else => {
                    const live = posix.openatZ(posix.AT.FDCWD, "/dev/tty", tty_flags, 0) catch |e| {
                        if (e == error.NoDevice) return null;
                        return e;
                    };
                    _ = posix.system.close(live);
                    return error.TerminalUnavailable;
                },
            }
        }
    }

    fn resumeJob(self: Terminal, background: bool, child: State) !bool {
        const leader = try state(self.leader, true);
        const needs_tty = leader == .needs_terminal or child == .needs_terminal;
        const suspended = leader == .suspended or child == .suspended;
        if (!needs_tty and !suspended and !background) return false;
        var current = try foregroundGroup(self.fd, null);
        if (suspended and current == self.leader) {
            try send(-self.leader, .TSTP);
            try send(0, .TSTP);
            current = try foregroundGroup(self.fd, null);
        } else if (needs_tty and current != null and
            current != self.leader and current != self.caller)
        {
            continued.store(false, .monotonic);
            try send(0, .TTIN);
            current = try foregroundGroup(self.fd, null);
            if (current != null and current != self.leader and current != self.caller) {
                if (!continued.load(.monotonic)) return error.TerminalUnavailable;
                return true;
            }
        }
        if (current == self.caller) current = try foregroundGroup(self.fd, self.leader);
        const in_background = current != null and current != self.leader;
        if (suspended or !in_background) try send(-self.leader, .CONT);
        return in_background;
    }

    fn spawn(io: Io, options: std.process.SpawnOptions, tty: ?Terminal) !Child {
        if (tty == null) return std.process.spawn(io, options);
        setHandler(.TTOU, SIG.DFL);
        defer setHandler(.TTOU, SIG.IGN);
        if (builtin.os.tag != .linux) return std.process.spawn(io, options);
        var original: posix.Sigaction = undefined;
        posix.sigaction(.TSTP, null, &original);
        if (original.handler.handler == SIG.IGN) return std.process.spawn(io, options);
        posix.sigaction(.TSTP, &.{
            .handler = .{ .handler = untilExec },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        }, null);
        defer posix.sigaction(.TSTP, &original, null);
        return std.process.spawn(io, options);
    }

    fn hold(caller: posix.pid_t, shared: *Signal) noreturn {
        setHandler(.TTOU, SIG.DFL);
        signal = shared;
        _ = shared.cmpxchgStrong(0, local_signal.load(.monotonic), .monotonic, .monotonic);
        var fds: [0]posix.pollfd = .{};
        while (posix.getppid() == caller) _ = posix.system.poll(&fds, 0, 250);
        if (builtin.link_libc) std.c._exit(1);
        std.os.linux.exit_group(1);
    }

    fn acquire() !?Terminal {
        const opened = posix.openatZ(posix.AT.FDCWD, "/dev/tty", tty_flags, 0);
        const fd = opened catch |err| switch (err) {
            error.NoDevice, error.FileNotFound, error.PermissionDenied, error.AccessDenied => null,
            else => return err,
        } orelse return null;
        errdefer _ = posix.system.close(fd);
        const caller: posix.pid_t = if (builtin.link_libc)
            getpgrp()
        else
            @intCast(std.os.linux.getpgid(0));
        if (try foregroundGroup(fd, null) == null) {
            _ = posix.system.close(fd);
            return null;
        }
        const page = try posix.mmap(null, @sizeOf(Signal), .{ .READ = true, .WRITE = true }, .{
            .TYPE = .SHARED,
            .ANONYMOUS = true,
        }, -1, 0);
        errdefer posix.munmap(page);
        const relay: *align(std.heap.page_size_min) Signal = @ptrCast(page.ptr);
        relay.* = .init(0);
        setHandler(.TTIN, SIG.DFL);
        errdefer setHandler(.TTIN, SIG.IGN);
        const pid = posix.system.getpid();
        const rc = posix.system.fork();
        if (posix.errno(rc) != .SUCCESS) return error.SystemResources;
        if (rc == 0) hold(pid, relay);
        const leader: posix.pid_t = @intCast(rc);
        errdefer stop(leader);
        if (posix.system.setpgid(leader, leader) != 0) return error.GroupUnavailable;
        try interrupted();
        const current = try foregroundGroup(fd, null);
        if (current == caller) _ = try foregroundGroup(fd, leader);
        return .{
            .fd = fd,
            .caller = caller,
            .leader = leader,
            .relay = relay,
            .background = current != caller,
        };
    }

    fn forward(self: Terminal) void {
        const raw = self.relay.load(.monotonic);
        if (raw != 0) cancel(@fromBackingInt(raw));
    }

    fn deinit(self: Terminal) void {
        setHandler(.TTIN, SIG.IGN);
        self.forward();
        posix.munmap(std.mem.asBytes(self.relay));
    }

    fn restore(self: Terminal) !bool {
        defer _ = posix.system.close(self.fd);
        if (try foregroundGroup(self.fd, null) != self.leader) return false;
        return try foregroundGroup(self.fd, self.caller) != null;
    }

    fn recordInterrupt(self: Terminal, status: Child.Term) void {
        if (status != .signal) return;
        const sig = status.signal;
        if (sig != .INT and sig != .QUIT) return;
        if (self.relay.load(.monotonic) == @backingInt(sig)) job_interrupt = sig;
    }

    fn stop(leader: posix.pid_t) void {
        _ = posix.system.kill(leader, .KILL);
        reap(leader) catch |err| cleanupFailed("terminal group", err);
    }
};

fn groupMembers(pid: posix.pid_t, members: *[2]posix.pid_t) c_int {
    return proc_listpgrppids(pid, members, @sizeOf([2]posix.pid_t));
}

// Darwin counts zombies. Keep the leader unreaped until it is the only
// member. No operation can then observe an unrelated recycled group.
fn waitDarwin(io: Io, pid: posix.pid_t) !void {
    var members: [2]posix.pid_t = undefined;
    while (true) { // tiger: event-loop -- wait until only the unreaped leader remains.
        if (try state(pid, false) == .exited) {
            const count = groupMembers(pid, &members);
            if (count == 1 and members[0] == pid) return;
            if (count == 2) try send(-pid, .KILL);
        }
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn reap(pid: posix.pid_t) !void {
    while (true) { // tiger: event-loop -- reap adopted children until ECHILD.
        var info: i32 = undefined;
        const rc = posix.system.waitpid(pid, &info, 0);
        switch (posix.errno(rc)) {
            .SUCCESS, .INTR => continue,
            .CHILD => return,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn wait(io: Io, child: *Child, capture: *Capture, terminal: ?Terminal) !Child.Term {
    const pid = child.id.?;
    const group = if (terminal) |tty| tty.leader else pid;
    const observed = observe(io, pid, capture, group, terminal);
    const restored = if (terminal) |tty| tty.restore() catch |err| failed: {
        cleanupFailed("terminal", err);
        break :failed false;
    } else false;
    const killed = send(-group, .KILL);
    if (builtin.os.tag == .macos and terminal == null) try waitDarwin(io, group);
    const status = try child.wait(io);
    if (builtin.os.tag == .macos and terminal != null) try waitDarwin(io, group);
    if (builtin.os.tag == .linux or terminal != null) try reap(-group);
    if (restored) terminal.?.recordInterrupt(status);
    try killed;
    try observed;
    if (!capture.pending()) return status;
    const started = Io.Timestamp.now(io, .awake);
    while (capture.pending()) {
        if (started.durationTo(.now(io, .awake)).toMilliseconds() >= grace_ms) {
            capture.incomplete = true;
            break;
        }
        capture.drain(0) catch |err| switch (err) {
            error.IncompleteCommandOutput => {
                capture.incomplete = true;
                break;
            },
            else => return err,
        };
    }
    return status;
}

pub const Command = struct {
    argv: []const Text,
    cwd: Child.Cwd,
    env: *const std.process.Environ.Map,
    limit: usize,
    terminal: bool = false,

    fn execute(
        self: Command,
        io: Io,
        capture: *Capture,
        benchmark: bool,
        subcommand: ?Text,
    ) !Child.Term {
        const supervised = benchmark or audit != null;
        if (supervised) try interrupted();
        const diagnostic_pipe = !benchmark or subcommand != null;
        if (diagnostic_pipe) try capture.log.ensureTotalCapacity(capture.arena, tail_bytes);
        // An inherited SIG_IGN automatically reaps children on Linux.
        // Every command here needs its own waitable terminal status.
        setHandler(.CHLD, SIG.DFL);
        const tty = if (self.terminal and audit != null) try Terminal.acquire() else null;
        defer if (tty) |t| t.deinit();
        var child = Terminal.spawn(io, .{
            .argv = self.argv,
            .environ_map = self.env,
            .cwd = self.cwd,
            .pgid = if (tty) |t| t.leader else if (supervised) 0 else null,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = if (diagnostic_pipe) .pipe else .inherit,
        }, tty) catch |err| {
            if (tty) |t| {
                _ = t.restore() catch |e| cleanupFailed("terminal", e);
                Terminal.stop(t.leader);
            }
            return err;
        };
        defer child.kill(io);
        capture.takeStreams(&child);
        defer capture.close();
        const status = if (supervised)
            try wait(io, &child, capture, tty)
        else
            try collect(io, &child, capture);
        if (audit) |writer| {
            notice.end = 0;
            self.report(&notice, subcommand, status, capture, true) catch {
                notice.end = 0;
            };
            try interrupted();
            const failed_git = subcommand != null and
                (!status.success() or capture.log.items.len != 0);
            const invalid = capture.incomplete or capture.overflow or capture.truncated;
            if (failed_git or invalid)
                try self.report(writer, subcommand, status, capture, false);
        }
        return status;
    }

    fn report(
        self: Command,
        writer: *Io.Writer,
        subcommand: ?Text,
        status: Child.Term,
        capture: *const Capture,
        stopping: bool,
    ) !void {
        var buf: [64]u8 = undefined;
        const exe = std.fs.path.basename(self.argv[0]);
        const label = if (stopping and exe.len > 48) exe[exe.len - 48 ..] else exe;
        try writer.print("{s} ", .{label});
        if (subcommand) |name| {
            try writer.print("{s} ", .{name});
        } else if (std.mem.eql(u8, exe, "git")) {
            try writer.print("{s} ", .{gitSubcommand(self.argv[1..])});
        }
        try writer.print("{s}: ", .{describe(status, &buf)});
        if (capture.truncated and !stopping) try writer.writeAll("[diagnostic truncated] ");
        const log = capture.log.items;
        try writer.writeAll(if (stopping) log[log.len -| tail_bytes..] else log);
        try writer.writeByte('\n');
    }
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

fn collect(io: Io, child: *Child, capture: *Capture) !Child.Term {
    const pid = child.id.?;
    observe(io, pid, capture, null, null) catch |err| {
        // On local failure even a command ignoring TERM must be waitable.
        try send(pid, .KILL);
        _ = try child.wait(io);
        return err;
    };
    return child.wait(io);
}

pub fn foreground(
    alloc: std.mem.Allocator,
    io: Io,
    cmd: Command,
    stderr_limit: usize,
) !std.process.RunResult {
    var capture = Capture{ .arena = alloc, .limit = cmd.limit, .stderr_limit = stderr_limit };
    defer capture.out.deinit(alloc);
    defer capture.log.deinit(alloc);
    const status = try cmd.execute(io, &capture, false, null);
    if (capture.overflow or capture.truncated) return error.StreamTooLong;
    if (capture.incomplete) return error.IncompleteCommandOutput;
    const stdout = try capture.out.toOwnedSlice(alloc);
    errdefer alloc.free(stdout);
    return .{ .term = status, .stdout = stdout, .stderr = try capture.log.toOwnedSlice(alloc) };
}

pub fn git(
    arena: std.mem.Allocator,
    io: Io,
    cmd: Command,
    name: Text,
    comptime supervised: bool,
) !Text {
    return run(arena, io, cmd, name, supervised);
}

// Zig streams diagnostics live. Git warnings invalidate a scan.
fn run(
    arena: std.mem.Allocator,
    io: Io,
    cmd: Command,
    subcommand: ?Text,
    comptime supervised: bool,
) !Text {
    var capture = Capture{ .arena = arena, .limit = cmd.limit };
    const status = try cmd.execute(io, &capture, supervised, subcommand);
    if (!status.success() or capture.log.items.len != 0 or (supervised and reason() != null)) {
        if (supervised) {
            failure = .{
                .git = subcommand,
                .status = status,
                .log = capture.log.items,
                .truncated = capture.truncated,
            };
            try interrupted();
        } else if (audit == null and !builtin.is_test) {
            const name = subcommand orelse return error.BuildFailed;
            var buf: [64]u8 = undefined;
            const note = if (capture.truncated) "[diagnostic truncated] " else "";
            std.debug.print("git {s} {s}: {s}{s}", .{
                name, describe(status, &buf), note, capture.log.items,
            });
        }
        return if (subcommand != null) error.GitFailed else error.BuildFailed;
    }
    if (capture.incomplete) return error.IncompleteCommandOutput;
    if (capture.overflow) return error.StreamTooLong;
    return capture.out.items;
}

pub fn zig(
    arena: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    cwd: Text,
    argv: []const Text,
) !Text {
    return run(arena, io, .{
        .env = env,
        .cwd = .{ .path = cwd },
        .argv = argv,
        .limit = 1 << 20,
    }, null, true);
}
