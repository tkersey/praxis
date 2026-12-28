const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const SIG = posix.SIG;
const Child = std.process.Child;

const checkout = @import("checkout.zig");
const Command = checkout.Query;

fn setHandler(sig: SIG, handler: ?posix.Sigaction.handler_fn) void {
    posix.sigaction(sig, &.{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);
}

// A kernel can report signals with no Zig enum name.
fn describe(status: Child.Term, buf: *[64]u8) Text {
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

extern "c" fn waitid(kind: c_int, id: posix.pid_t, info: *posix.siginfo_t, flags: c_int) c_int;
const wait_flags = switch (@import("builtin").os.tag) {
    .macos => 4 | posix.W.NOHANG | 0x20,
    .linux => posix.W.EXITED | posix.W.NOHANG | posix.W.NOWAIT,
    else => @compileError("checkout verification requires macOS or Linux"),
};

fn stop(pid: posix.pid_t) !void {
    posix.kill(pid, .KILL) catch |err| switch (err) {
        error.ProcessNotFound => {},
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
    truncated: bool = false,
    overflow: bool = false,
    incomplete: bool = false,

    fn checkedOutput(self: *const Capture) !Text {
        if (self.incomplete) return error.IncompleteCommandOutput;
        if (self.overflow or self.truncated) return error.StreamTooLong;
        return self.out.items;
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
        while (try self.poll(0) == null) continue;
        for (self.fds) |fd| {
            if (fd.fd >= 0 and fd.revents & posix.POLL.HUP == 0) {
                self.incomplete = true;
                return;
            }
        }
        while (self.pending()) try self.drain(0);
    }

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
            if (self.truncated) return self.appendTail(bytes);
            if (bytes.len > log_bytes_max - self.log.items.len) {
                self.truncated = true;
                return self.appendTail(bytes);
            }
            return self.log.appendSlice(self.arena, bytes);
        }
        if (self.overflow) return;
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
    while (capture.pending()) {
        if (ending == null and try exited(pid)) ending = .now(io, .awake);
        if (ending) |started| {
            if (started.durationTo(.now(io, .awake)).toMilliseconds() >= grace_ms)
                return capture.finishClosed();
        }
        try capture.drain(delay_ms);
        delay_ms = @min(20, delay_ms * 2);
    }
}

fn execute(io: Io, cmd: Command, capture: *Capture) !Child.Term {
    try capture.log.ensureTotalCapacity(capture.arena, tail_bytes);
    // An inherited SIG_IGN automatically reaps children on Linux.
    // Every command here needs its own waitable terminal status.
    setHandler(.CHLD, SIG.DFL);
    var child = try std.process.spawn(io, .{
        .argv = cmd.argv,
        .environ_map = cmd.env,
        .cwd = cmd.cwd,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    capture.takeStreams(&child);
    defer capture.close();
    return collect(io, &child, capture);
}

fn collect(io: Io, child: *Child, capture: *Capture) !Child.Term {
    const pid = child.id.?;
    observe(io, pid, capture) catch |err| {
        // On local failure even a command ignoring TERM must be waitable.
        try stop(pid);
        _ = try child.wait(io);
        return err;
    };
    return child.wait(io);
}

pub const verifier = checkout.Runner{ .run = git };

pub fn git(arena: std.mem.Allocator, io: Io, cmd: Command, name: Text) !Text {
    var capture = Capture{ .arena = arena, .limit = cmd.limit };
    const status = try execute(io, cmd, &capture);
    if (!builtin.is_test and (!status.success() or capture.log.items.len != 0)) {
        var buf: [64]u8 = undefined;
        const note = if (capture.truncated) "[diagnostic truncated] " else "";
        std.debug.print("git {s} {s}: {s}{s}", .{
            name, describe(status, &buf), note, capture.log.items,
        });
    }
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
