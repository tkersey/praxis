//! Stand in for Git or Zig to interrupt a measurement during checkout or build.
const std = @import("std");
const posix = std.posix;
const eql = std.mem.eql;

fn setHandler(sig: posix.SIG, handler: ?posix.Sigaction.handler_fn) void {
    posix.sigaction(sig, &.{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);
}

fn acknowledge(_: posix.SIG) callconv(.c) void {
    const msg = "driver received TERM\n";
    _ = std.c.write(2, msg, msg.len);
}

fn stopped(sig: posix.SIG) callconv(.c) void {
    acknowledge(sig);
    std.c._exit(1);
}

fn under(parent: []const u8, path: []const u8) !void {
    if (path.len <= parent.len or !std.mem.startsWith(u8, path, parent) or path[parent.len] != '/')
        return error.OutsideScratch;
}

fn wait(io: std.Io, calls: ?[]const u8, stubborn: bool) !u8 {
    setHandler(.TERM, if (stubborn) acknowledge else stopped);
    if (calls) |path| {
        // Git's stderr is captured. Each invocation appends one readiness byte.
        const fd = try posix.openat(posix.AT.FDCWD, path, .{
            .ACCMODE = .WRONLY,
            .APPEND = true,
        }, 0);
        defer _ = std.c.close(fd);
        if (std.c.write(fd, "G", 1) != 1) return error.MissingMarker;
    } else std.debug.print("driver ready\n", .{});
    try std.Io.sleep(io, .fromSeconds(5), .awake);
    return 2;
}

fn forward(io: std.Io, mode: []const u8) !u8 {
    if (std.mem.startsWith(u8, mode, "linger")) {
        // Hold the stream past the grace period but leave when the reader
        // closes it, even when this is a foreground command with no group.
        var fds = [_]posix.pollfd{.{ .fd = 2, .events = 0, .revents = 0 }};
        _ = try posix.poll(&fds, 5000);
        return 0;
    }
    try io.sleep(.fromMilliseconds(150), .awake);
    try std.Io.File.stderr().writeStreamingAll(io, "late warning\n");
    return 0;
}

fn audit(init: std.process.Init, git: []const u8) !u8 {
    if (posix.system.setpgid(0, 0) != 0) return error.TestGroupUnavailable;
    const process = @import("audit_process.zig");
    const arena = init.arena.allocator();
    var log = std.Io.Writer.Allocating.init(arena);
    const mode = init.environ_map.get("PRAXIS_TEST").?;
    const ignore = eql(u8, mode, "ignored-audit");
    for ([_]posix.SIG{ .INT, .QUIT }) |sig|
        setHandler(sig, if (ignore) posix.SIG.IGN else posix.SIG.DFL);
    try process.begin(&log.writer);
    const long_path: [500]u8 = @splat('p');
    const early = eql(u8, mode, "early-audit");
    if (early) process.cleanupFailed(&long_path, error.AccessDenied);
    const result = process.foreground(arena, init.io, .{
        .argv = &.{ git, "-C", ".", "rev-parse" },
        .env = init.environ_map,
        .cwd = .inherit,
        .limit = 4096,
    }, 4096);
    if (early or eql(u8, mode, "late-audit")) {
        if (!early) process.cleanupFailed(&long_path, error.AccessDenied);
        try posix.kill(posix.system.getpid(), .TERM);
    }
    process.finish() catch return 1;
    try std.Io.File.stderr().writeStreamingAll(init.io, log.written());
    _ = result catch |err| {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        return 2;
    };
    return 0;
}

fn ignored(parent: posix.pid_t, code: u8) !u8 {
    try posix.kill(parent, .INT);
    try posix.kill(parent, .QUIT);
    return code;
}

fn auditFailure(io: std.Io, mode: []const u8, exe: []const u8) !u8 {
    if (eql(u8, mode, "stop-audit")) {
        setHandler(.TERM, stopped);
        try posix.kill(posix.getppid(), .QUIT);
        try io.sleep(.fromSeconds(5), .awake);
        return 0;
    }
    if (eql(u8, mode, "linger-failure")) {
        _ = try std.process.spawn(io, .{ .argv = &.{ exe, "forward" } });
    } else try largeOutput(io, .stdout());
    try std.Io.File.stderr().writeStreamingAll(io, "failed scan\n");
    if (eql(u8, mode, "oversize-stall")) try io.sleep(.fromSeconds(5), .awake);
    return 78;
}

// Establish a blocked, catchable HUP even when tests run under nohup.
fn masked(io: std.Io, exe: []const u8, mode: []const u8) !u8 {
    try posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 });
    var mask = posix.sigemptyset();
    posix.sigaddset(&mask, .HUP);
    posix.sigaddset(&mask, .TERM);
    posix.sigprocmask(posix.SIG.BLOCK, &mask, null);
    setHandler(.HUP, posix.SIG.DFL);
    const ignore = eql(u8, mode, "ignored");
    for ([_]posix.SIG{ .INT, .QUIT }) |sig|
        setHandler(sig, if (ignore) posix.SIG.IGN else posix.SIG.DFL);
    return std.process.replace(io, .{ .argv = &.{exe} });
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    const env = init.environ_map;
    const mode = env.get("PRAXIS_TEST") orelse return error.NoFixture;
    if (eql(u8, args[1], "masked")) return masked(io, args[2], mode);
    if (eql(u8, args[1], "forward")) return forward(io, mode);
    if (eql(u8, args[1], "audit")) return audit(init, args[2]);
    const parent = posix.getppid();
    if (parent <= 1) return error.MissingParent;
    _ = std.c.alarm(10);
    if (eql(u8, args[1], "git-worker")) {
        // A long prefix must not displace the shutdown acknowledgment.
        try largeOutput(io, .stderr());
        return wait(io, env.get("PRAXIS_GIT_CALLS").?, false);
    }
    if (eql(u8, std.fs.path.basename(args[0]), "git")) {
        if (eql(u8, mode, "stop-audit") or eql(u8, mode, "linger-failure") or
            eql(u8, mode, "oversize-failure") or eql(u8, mode, "oversize-stall"))
            return auditFailure(io, mode, args[0]);
        if (eql(u8, mode, "repeat")) return wait(io, env.get("PRAXIS_GIT_CALLS").?, true);
        if (eql(u8, mode, "forward") or eql(u8, mode, "linger")) {
            // The helper owns the last bytes even after this wrapper returns.
            _ = try std.process.spawn(io, .{ .argv = &.{ args[0], "forward" } });
            return 0;
        }
        if (eql(u8, mode, "warning")) {
            var limit = try posix.getrlimit(.FSIZE);
            limit.cur = 0;
            try posix.setrlimit(.FSIZE, limit);
            setHandler(.XFSZ, posix.SIG.IGN);
            // Git can exit successfully even if writing its warning failed.
            const warning = "skipped directory\n";
            _ = std.c.write(2, warning, warning.len);
            return 0;
        }
        if (eql(u8, mode, "oversize")) return oversizedGit(io, .stdout);
        if (eql(u8, mode, "ignored-audit")) return ignored(parent, 0);
        if (eql(u8, mode, "late-audit") or eql(u8, mode, "early-audit")) {
            const log: [520]u8 = @splat('x');
            try std.Io.File.stderr().writeStreamingAll(io, &log ++ "end");
            return 73;
        }
        if (eql(u8, mode, "oversize-diagnostic")) return oversizedGit(io, .stderr);
        if (eql(u8, mode, "diagnostic")) {
            const log = std.Io.File.stderr();
            try log.writeStreamingAll(io, "driver ready\n");
            try largeOutput(io, .stdout());
            try largeOutput(io, log);
            try log.writeStreamingAll(io, "end of diagnostic\n");
            return 1;
        }
        // Only the helper can acknowledge TERM. Killing just Git cannot pass.
        setHandler(.TERM, posix.SIG.IGN);
        var helper = try std.process.spawn(io, .{ .argv = &.{ args[0], "git-worker" } });
        _ = try helper.wait(io);
        return 2;
    }
    if (eql(u8, args[1], "worker")) {
        // This pipe keeps the harness listening after the driver has died.
        std.debug.print("worker ready\n", .{});
        try posix.kill(parent, .TERM);
        try std.Io.sleep(io, .fromSeconds(3), .awake);
        std.debug.print("worker escaped\n", .{});
        return 1;
    }
    return runZig(init, args[1], mode);
}

fn runZig(init: std.process.Init, command: []const u8, mode: []const u8) !u8 {
    const io = init.io;
    const alloc = init.arena.allocator();
    const env = init.environ_map;
    const dir = std.Io.Dir.cwd();
    const tmp = env.get("TMPDIR").?;
    try under(env.get("PRAXIS_SCRATCH").?, tmp);
    try under(tmp, try std.process.currentPathAlloc(io, alloc));
    const global = env.get("ZIG_GLOBAL_CACHE_DIR").?;
    const local = env.get("ZIG_LOCAL_CACHE_DIR").?;
    try under(tmp, global);
    try under(tmp, local);
    if (eql(u8, global, local) or env.get("ZIG_LOCAL_PKG_DIR") != null) return error.SharedCache;
    try dir.createDirPath(io, global);
    try dir.createDirPath(io, local);
    if (dir.access(io, "ignored.zig", .{})) |_| {
        return error.IgnoredInput;
    } else |err| if (err != error.FileNotFound) return err;
    if (eql(u8, command, "version")) {
        const version = try dir.readFileAlloc(io, ".zigversion", alloc, .limited(100));
        try std.Io.File.stdout().writeStreamingAll(io, version);
        return 0;
    }
    if (!eql(u8, command, "build")) return error.BadCommand;
    if (eql(u8, mode, "wait")) return wait(io, null, false);
    std.debug.print("driver ready\n", .{});
    if (eql(u8, mode, "ignored")) return ignored(posix.getppid(), 73);
    if (eql(u8, mode, "exit")) return 73;
    if (eql(u8, mode, "oversize") or eql(u8, mode, "oversize-failure")) {
        try largeOutput(io, .stdout());
        return if (eql(u8, mode, "oversize")) 0 else 73;
    }
    if (@import("builtin").os.tag == .linux and eql(u8, mode, "realtime")) {
        // musl reserves 32–34. Use a real-time signal above that range.
        const sig: posix.SIG = @fromBackingInt(40);
        setHandler(sig, posix.SIG.DFL);
        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, sig);
        posix.sigprocmask(posix.SIG.UNBLOCK, &mask, null);
        try posix.kill(std.c.getpid(), sig);
        return error.ExpectedSignal;
    }
    if (eql(u8, mode, "empty")) return 0;
    var child = try std.process.spawn(io, .{
        .argv = &.{ try std.process.executablePathAlloc(io, alloc), "worker" },
        .stdout = if (eql(u8, mode, "closed")) .ignore else .inherit,
    });
    _ = try child.wait(io);
    return 3;
}

fn oversizedGit(io: std.Io, stream: enum { stdout, stderr }) !u8 {
    if (stream == .stdout) {
        try largeOutput(io, .stdout());
        return 0;
    }
    const log = std.Io.File.stderr();
    for (0..3) |_| try largeOutput(io, log);
    try log.writeStreamingAll(io, "end of oversized diagnostic\n");
    return 79;
}

fn largeOutput(io: std.Io, file: std.Io.File) !void {
    const block: [8192]u8 = @splat('x');
    for (0..256) |_| try file.writeStreamingAll(io, &block);
}
