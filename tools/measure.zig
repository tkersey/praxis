const std = @import("std");
const checkout = @import("checkout.zig");
const environment = @import("environment.zig");
const process = @import("process.zig");
const machine = @import("machine.zig");
const workload = @import("workload.zig");
const Dir = std.Io.Dir;
const Text = []const u8;
const sources = [_]Text{
    "tools/measure.zig", "tools/checkout.zig", "tools/environment.zig", "tools/process.zig",
    "tools/machine.zig", "tools/workload.zig",
};
pub const inputs = [_]Text{ ".zigversion", "build.zig", "build.zig.zon", workload.manifest } ++ sources;

fn identity(path: [:0]const u8) ![3]u64 {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &st)) != .SUCCESS or
            !st.mask.INO) return error.StatFailed;
        return .{ st.dev_major, st.dev_minor, st.ino };
    }
    var st: std.c.Stat = undefined;
    if (std.c.stat(path, &st) != 0) return error.StatFailed;
    return .{ 0, @as(u32, @bitCast(st.dev)), st.ino };
}

// Lexical containment misses aliases on a case-insensitive volume. Compare each
// ancestor to the source before creating any directory, even a cache.
fn temporary(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Text {
    const parent = try Dir.cwd().realPathFileAlloc(io, env.get("TMPDIR") orelse "/tmp", arena);
    var here: Text = parent;
    const root = try identity(".");
    while (true) {
        const ancestor = try identity(try arena.dupeSentinel(u8, here, 0));
        if (std.mem.eql(u64, &root, &ancestor)) return error.TemporaryDirectoryInsideCheckout;
        here = std.fs.path.dirname(here) orelse break;
    }
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const name = "praxis-measure-" ++ std.fmt.bytesToHex(nonce, .lower);
    const path = try std.fs.path.join(arena, &.{ parent, name });
    try Dir.createDirAbsolute(io, path, .fromMode(0o700));
    return path;
}

fn sample(init: std.process.Init, scratch: Text) !Text {
    const io = init.io;
    const arena = init.arena.allocator();
    const snapshot = try std.fs.path.join(arena, &.{ scratch, "source" });
    try Dir.createDirAbsolute(io, snapshot, .default_dir);
    const before = try checkout.verify(arena, io, init.environ_map, ".", &inputs, .{ .scratch = scratch, .snapshot = snapshot });
    const files = try Dir.openDirAbsolute(io, snapshot, .{});
    defer files.close(io);
    // A previously installed binary must not attribute its checks to a
    // different implementation in the measured commit.
    inline for (sources) |path| {
        const compiled = @embedFile(path["tools/".len..]);
        const saved = try files.readFileAlloc(io, path, arena, .unlimited);
        if (!std.mem.eql(u8, saved, compiled)) return error.RebuildMeasurementTool;
    }
    const manifest = try workload.load(arena, io, files);
    const version = std.mem.trim(u8, try files.readFileAlloc(io, ".zigversion", arena, .limited(128)), " \r\n");
    if (!std.mem.eql(u8, version, @import("builtin").zig_version_string)) return error.WrongCompiler;
    var argv = workload.command;
    const compiler = try environment.select(arena, io, init.environ_map, argv[0]);
    argv[0] = compiler.exe;
    var env = compiler.env;
    try env.put("TMPDIR", scratch);
    try env.put("ZIG_GLOBAL_CACHE_DIR", try std.fs.path.join(arena, &.{ scratch, "global" }));
    try env.put("ZIG_LOCAL_CACHE_DIR", try std.fs.path.join(arena, &.{ scratch, "local" }));
    const actual = try process.zig(arena, io, &env, snapshot, &.{ argv[0], "version" });
    if (!std.mem.eql(u8, std.mem.trim(u8, actual, " \r\n"), version)) return error.WrongCompiler;

    const host = try machine.describe(arena, io, &env, snapshot, version);
    const start = try machine.timestamp(arena, io);
    const output = try process.zig(arena, io, &env, snapshot, &argv);
    const after = try checkout.verify(arena, io, init.environ_map, ".", &inputs, .{ .scratch = scratch });
    if (!std.mem.eql(u8, before.commit, after.commit) or !std.mem.eql(u8, before.tree, after.tree))
        return error.CheckoutChanged;
    return std.json.Stringify.valueAlloc(arena, .{
        .start = start,
        .source = before,
        .environment = host,
        .workload = manifest,
        .samples = try workload.check(arena, manifest.value, version, output),
    }, .{ .whitespace = .indent_2 });
}

pub fn main(init: std.process.Init) u8 {
    if (process.begin(init) catch |err| return process.diagnose(init.io, err)) |status| return status;
    measure(init) catch |err| return process.diagnose(init.io, err);
    return 0;
}

fn measure(init: std.process.Init) !void {
    const scratch = try temporary(init.arena.allocator(), init.io, init.environ_map);
    const report = sample(init, scratch);
    try Dir.cwd().deleteTree(init.io, scratch);
    try process.finish();
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.print("{s}\n", .{try report});
    try out.interface.flush();
}
