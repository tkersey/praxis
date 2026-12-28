const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const SIG = posix.SIG;
const Child = std.process.Child;

const checkout = @import("checkout.zig");
const Command = checkout.Query;

var signal = std.atomic.Value(u32).init(0);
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
    return null;
}

fn interrupted() !void {
    if (reason() != null) return error.Interrupted;
}

// After scratch removal (worker) or reap (launcher), nothing needs to
// defer termination. A signal either won before this handoff or exits
// even in a blocked write. Never publish after the former.
fn endDeferral() ?SIG {
    for ([_]SIG{ .INT, .QUIT }) |sig| {
        var action: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &action);
        if (action.handler.handler == cancel) setHandler(sig, SIG.DFL);
    }
    _ = signal.fetchOr(delivering, .monotonic);
    return reason();
}

fn finishInterrupt(sig: SIG) !void {
    if (sig != .INT and sig != .QUIT) return;
    if (!inForeground()) return;
    setHandler(sig, SIG.DFL);
    try send(posix.system.getpid(), sig);
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, sig);
    posix.sigprocmask(SIG.UNBLOCK, &mask, null);
}

// The caller already asked to stop. Try one small diagnostic on a
// receptive sink, including the driver's acknowledgment when available.
fn stopped(sig: SIG, detail: Text) void {
    // TOSTOP may suspend a background writer even after poll says writable.
    setHandler(.TTOU, SIG.IGN);
    var fds = [_]posix.pollfd{.{ .fd = 2, .events = posix.POLL.OUT, .revents = 0 }};
    if ((posix.poll(&fds, 0) catch 0) != 0 and fds[0].revents & posix.POLL.OUT != 0) {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "TigerStyle stopped: SIG{t}\n{s}", .{
            sig, detail,
        }) catch return;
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
            }, null) != 0) return;
        }
        _ = posix.system.write(2, msg.ptr, msg.len);
    }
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
        if (sig != .TERM) {
            var action: posix.Sigaction = undefined;
            posix.sigaction(sig, null, &action);
            if (action.handler.handler == SIG.IGN) continue;
        }
        setHandler(sig, cancel);
        posix.sigaddset(&managed, sig);
    }
    posix.sigprocmask(SIG.UNBLOCK, &managed, null);
}

fn beginWorker() !void {
    setHandler(.XFSZ, untilExec);
    // Only this single-command worker can inherit orphaned helpers.
    if (@import("builtin").os.tag == .linux) {
        _ = try posix.prctl(.SET_CHILD_SUBREAPER, .{ 1, 0, 0, 0 });
    } else {
        // Establish that group membership is observable before starting work.
        var members: [2]posix.pid_t = undefined;
        if (groupMembers(getpgrp(), &members) <= 0) return error.GroupUnavailable;
    }
    setHandler(.TTOU, SIG.IGN);
    try interrupted();
}

// POSIX waitid(P_PID, ..., WEXITED | WNOHANG | WNOWAIT) observes death
// without releasing the group leader's PID. This keeps the group address
// ours until every remaining worker is signaled, even if it closed stdout.
extern "c" fn waitid(kind: c_int, id: posix.pid_t, info: *posix.siginfo_t, flags: c_int) c_int;
const wait_flags = switch (@import("builtin").os.tag) {
    .macos => 4 | posix.W.NOHANG | 0x20,
    .linux => posix.W.EXITED | posix.W.NOHANG | posix.W.NOWAIT,
    else => @compileError("command groups require macOS or Linux"),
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
    problem: ?anyerror = null,

    fn checkedOutput(self: *const Capture) !Text {
        if (self.problem) |err| return err;
        if (self.incomplete) return error.IncompleteCommandOutput;
        if (self.overflow or self.truncated) return error.StreamTooLong;
        return self.out.items;
    }

    fn result(
        self: *Capture,
        alloc: std.mem.Allocator,
        status: Child.Term,
    ) !std.process.RunResult {
        if (self.problem) |err| return err;
        if (self.overflow or self.truncated) return error.StreamTooLong;
        if (self.incomplete) return error.IncompleteCommandOutput;
        const stdout = try self.out.toOwnedSlice(alloc);
        errdefer alloc.free(stdout);
        return .{ .term = status, .stdout = stdout, .stderr = try self.log.toOwnedSlice(alloc) };
    }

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

    fn finishClosed(self: *Capture) !void {
        if (!self.pending()) return;
        while (try self.poll(0) == null) {
            if (reason() != null) return error.Interrupted;
        }
        for (self.fds) |fd| {
            if (fd.fd >= 0 and fd.revents & posix.POLL.HUP == 0) {
                self.incomplete = true;
                return;
            }
        }
        while (self.pending()) try self.drain(0);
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

    fn poll(self: *Capture, timeout: i32) !?bool {
        // A retry inside posix.poll restarts the full timeout on every
        // signal, starving both cancellation and the shutdown deadline.
        const ready = posix.system.poll(&self.fds, self.fds.len, timeout);
        switch (posix.errno(ready)) {
            .SUCCESS => {},
            .INTR => return null,
            .NOMEM => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
        return ready != 0;
    }

    // Give each channel one read, even on hangup. A flood on either
    // channel must leave time for cancellation and waitid.
    fn drain(self: *Capture, timeout: i32) !void {
        if (!(try self.poll(timeout) orelse return)) {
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

fn exited(pid: posix.pid_t) !bool {
    const linux = std.os.linux;
    const on_linux = builtin.os.tag == .linux;
    var info: if (on_linux) linux.siginfo_t else posix.siginfo_t = undefined;
    info.signo = @fromBackingInt(0);
    const result = if (on_linux)
        linux.errno(linux.waitid(.PID, pid, &info, wait_flags, null))
    else
        posix.errno(waitid(1, pid, &info, wait_flags));
    switch (result) {
        .SUCCESS => {},
        .INTR => return false,
        else => |err| return posix.unexpectedErrno(err),
    }
    return info.signo == .CHLD and info.code >= 1 and info.code <= 3;
}

fn observe(io: Io, pid: posix.pid_t, capture: *Capture) !void {
    var ending: ?Io.Timestamp = null;
    var delay_ms: i32 = 1;
    while (true) { // tiger: event-loop -- drain through driver exit and EOF or grace expiry.
        const exceeded = capture.stderr_limit != null and (capture.overflow or capture.truncated);
        if (exceeded and ending == null) ending = .now(io, .awake);
        if (!capture.stopping and reason() != null) {
            // No more commands will be launched. Protect the first reason
            // and its acknowledgment from subsequent foreground signals.
            var mask = posix.sigemptyset();
            for (managed_signals) |sig| posix.sigaddset(&mask, sig);
            posix.sigprocmask(SIG.BLOCK, &mask, null);
            capture.stopping = true;
            try send(-pid, .TERM);
            try send(-pid, .CONT);
            ending = .now(io, .awake);
        }
        // The leader can exit while a helper is forwarding a warning.
        // EOF caused by killing that helper cannot establish a clean scan.
        const done = try exited(pid);
        if (done) {
            if (!capture.pending()) return;
            if (ending == null) ending = .now(io, .awake);
        }
        if (ending) |started| {
            if (started.durationTo(.now(io, .awake)).toMilliseconds() >= grace_ms) {
                if (done) return capture.finishClosed();
                capture.incomplete = capture.pending();
                return;
            }
        }
        try capture.drain(delay_ms);
        delay_ms = @min(20, delay_ms * 2);
    }
}

extern "c" fn getpgrp() posix.pid_t;
extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;
extern "c" fn proc_listpgrppids(group: posix.pid_t, members: *[2]posix.pid_t, bytes: c_int) c_int;

fn inForeground() bool {
    const flags = posix.O{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOCTTY = true };
    const fd = posix.openatZ(posix.AT.FDCWD, "/dev/tty", flags, 0) catch return false;
    defer _ = posix.system.close(fd);
    const linux = std.os.linux;
    var group: posix.pid_t = 0;
    while (true) { // tiger: event-loop -- retry an interrupted terminal query.
        const err = if (builtin.link_libc) blk: {
            group = tcgetpgrp(fd);
            break :blk posix.errno(group);
        } else linux.errno(linux.tcgetpgrp(fd, &group));
        switch (err) {
            .SUCCESS => return group == if (builtin.link_libc)
                getpgrp()
            else
                @as(posix.pid_t, @intCast(linux.getpgid(0))),
            .INTR => continue,
            else => return false,
        }
    }
}

fn groupMembers(pid: posix.pid_t, members: *[2]posix.pid_t) c_int {
    return proc_listpgrppids(pid, members, @sizeOf([2]posix.pid_t));
}

// Darwin counts zombies. Keep the leader unreaped until it is the only
// member. No operation can then observe an unrelated recycled group.
fn waitDarwin(io: Io, pid: posix.pid_t) !void {
    var members: [2]posix.pid_t = undefined;
    while (true) { // tiger: event-loop -- wait until only the unreaped leader remains.
        if (try exited(pid)) {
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

fn wait(io: Io, child: *Child, capture: *Capture) !Child.Term {
    const pid = child.id.?;
    const observed = observe(io, pid, capture);
    const killed = send(-pid, .KILL);
    if (builtin.os.tag == .macos) try waitDarwin(io, pid);
    const status = try child.wait(io);
    if (builtin.os.tag == .linux) try reap(-pid);
    observed catch |err| {
        capture.problem = err;
    };
    killed catch |err| {
        if (capture.problem == null) capture.problem = err;
    };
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
            else => {
                if (capture.problem == null) capture.problem = err;
                break;
            },
        };
    }
    return status;
}

pub const verifier = checkout.Runner{ .run = git, .check = interrupted };

fn execute(io: Io, cmd: Command, capture: *Capture) !Child.Term {
    try interrupted();
    try capture.log.ensureTotalCapacity(capture.arena, tail_bytes);
    // An inherited SIG_IGN automatically reaps children on Linux.
    // Every command here needs its own waitable terminal status.
    setHandler(.CHLD, SIG.DFL);
    var child = try std.process.spawn(io, .{
        .argv = cmd.argv,
        .environ_map = cmd.env,
        .cwd = cmd.cwd,
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    capture.takeStreams(&child);
    defer capture.close();
    return wait(io, &child, capture);
}

var audit: ?*Io.Writer = null;
var notice_buffer: [480]u8 = undefined;
var notice = Io.Writer.fixed(&notice_buffer);
var cleanup_failure: ?anyerror = null;

pub fn begin(stderr: *Io.Writer) !void {
    manageSignals();
    try reserveStreams();
    try beginWorker();
    setHandler(.TTIN, SIG.IGN);
    audit = stderr;
}

pub fn cleanupFailed(path: Text, err: anyerror) void {
    const args = .{ path, @errorName(err) };
    const message = "failed to remove {s}: {s}\n";
    const writer = audit orelse return std.debug.print(message, args);
    if (cleanup_failure == null) cleanup_failure = err;
    writer.print(message, args) catch |failure| {
        cleanup_failure = failure;
    };
}

pub fn finish() !void {
    if (endDeferral()) |sig| {
        if (cleanup_failure) |err| {
            const args = .{@errorName(err)};
            const message = "cleanup error: {s}\n";
            const size = std.fmt.count(message, args);
            if (notice.unusedCapacityLen() < size) notice.end = 0;
            notice.print(message, args) catch return error.Interrupted;
        }
        const log = audit.?.buffered();
        const tail = log[log.len -| notice_buffer.len..];
        stopped(sig, if (notice.end != 0) notice.buffered() else tail);
        try finishInterrupt(sig);
        return error.Interrupted;
    }
    if (cleanup_failure) |err| return err;
}

fn run(io: Io, cmd: Command, capture: *Capture, subcommand: ?Text) !Child.Term {
    notice.end = 0;
    const status = try execute(io, cmd, capture);
    const writer = audit orelse return status;
    report(cmd, &notice, subcommand, status, capture, true) catch {
        notice.end = 0;
    };
    try interrupted();
    const failed_git = subcommand != null and (!status.success() or capture.log.items.len != 0);
    const invalid = capture.incomplete or capture.overflow or capture.truncated;
    if (failed_git or invalid or capture.problem != null)
        try report(cmd, writer, subcommand, status, capture, false);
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
        try writer.print("{s} ", .{checkout.gitSubcommand(self.argv[1..])});
    }
    try writer.print("{s}: ", .{describe(status, &buf)});
    if (capture.truncated and !stopping) try writer.writeAll("[diagnostic truncated] ");
    const log = capture.log.items;
    try writer.writeAll(if (stopping) log[log.len -| tail_bytes..] else log);
    try writer.writeByte('\n');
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
    const status = try run(io, cmd, &capture, null);
    return capture.result(alloc, status);
}

pub fn git(arena: std.mem.Allocator, io: Io, cmd: Command, name: Text) !Text {
    var capture = Capture{ .arena = arena, .limit = cmd.limit };
    const status = try run(io, cmd, &capture, name);
    if (capture.problem) |err| return err;
    if (!status.success() or capture.log.items.len != 0) return error.GitFailed;
    return capture.checkedOutput();
}
test "after a pause only closed streams establish complete command output" {
    const alloc = std.testing.allocator;
    for (0..4) |open| {
        var capture = Capture{ .arena = alloc, .limit = 1 };
        defer capture.out.deinit(alloc);
        defer capture.log.deinit(alloc);
        capture.fds = @splat(.{ .fd = -1, .events = posix.POLL.IN, .revents = 0 });
        defer capture.close();
        var writers: [2]posix.fd_t = @splat(-1);
        defer for (writers) |fd| {
            if (fd >= 0) _ = posix.system.close(fd);
        };
        for (&capture.fds, 0..) |*channel, i| {
            const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
            channel.fd = pipe[0];
            writers[i] = pipe[1];
            try std.testing.expectEqual(1, posix.system.write(pipe[1], "ab"[i..].ptr, 1));
            if (open & (@as(usize, 1) << @intCast(i)) == 0) {
                _ = posix.system.close(pipe[1]);
                writers[i] = -1;
            }
        }
        try capture.finishClosed();
        try std.testing.expectEqual(open != 0, capture.incomplete);
        if (open == 0) {
            try std.testing.expect(!capture.pending());
            try std.testing.expectEqualStrings("a", capture.out.items);
            try std.testing.expectEqualStrings("b", capture.log.items);
        }
    }
}
