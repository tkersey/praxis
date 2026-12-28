const std = @import("std");
const checkout = @import("checkout.zig");
const environment = @import("environment.zig");
const machine = @import("machine.zig");
const workload = @import("workload.zig");
const Dir = std.Io.Dir;
const process = @import("measure_process.zig");
const Text = []const u8;
const sources = [_]Text{
    "tools/measure.zig", "tools/checkout.zig", "tools/environment.zig",
    "tools/machine.zig", "tools/workload.zig", "tools/measure_process.zig",
};
pub const inputs = [_]Text{
    ".zigversion", "build.zig", "build.zig.zon", workload.manifest,
} ++ sources;

// Lexical containment misses aliases on a case-insensitive volume. Compare each
// ancestor to the source before creating any directory, even a cache.
fn temporary(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Text {
    const parent = try Dir.cwd().realPathFileAlloc(io, environment.temporaryRoot(env), arena);
    var path_to_check: ?Text = parent;
    const root = try environment.identity(.cwd(), ".");
    while (path_to_check) |here| : (path_to_check = std.fs.path.dirname(here)) {
        const ancestor = try environment.identity(.cwd(), here);
        if (std.mem.eql(u64, &root, &ancestor)) return error.TemporaryDirectoryInsideCheckout;
    }
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const name = "praxis-measure-" ++ std.fmt.bytesToHex(nonce, .lower);
    const path = try std.fs.path.join(arena, &.{ parent, name });
    try Dir.createDirAbsolute(io, path, .fromMode(0o700));
    return path;
}

fn verifySource(init: std.process.Init, scratch: Text, snapshot: ?Text) !checkout.Source {
    return checkout.verify(
        init.arena.allocator(),
        init.io,
        init.environ_map,
        ".",
        &inputs,
        process.verifier,
        .{ .measure = .{ .scratch = scratch, .snapshot = snapshot } },
    );
}

fn sample(init: std.process.Init, scratch: Text) !Text {
    const io = init.io;
    const arena = init.arena.allocator();
    const snapshot = try std.fs.path.join(arena, &.{ scratch, "source" });
    try Dir.createDirAbsolute(io, snapshot, .default_dir);
    const before = try verifySource(init, scratch, snapshot);
    const files = try Dir.openDirAbsolute(io, snapshot, .{});
    defer files.close(io);
    // A previously installed binary must not attribute its checks to a
    // different implementation in the measured commit.
    inline for (sources) |path| {
        const compiled = @embedFile(path["tools/".len..]);
        // One extra byte distinguishes an exact file from a matching prefix.
        const buffer = try arena.alloc(u8, compiled.len + 1);
        defer arena.free(buffer);
        const saved = try files.readFile(io, path, buffer);
        if (!std.mem.eql(u8, saved, compiled)) return error.RebuildMeasurementTool;
    }
    const manifest = try workload.load(arena, io, files);
    const pin = try files.readFileAlloc(io, ".zigversion", arena, .limited(128));
    const version = std.mem.trim(u8, pin, " \r\n");
    if (!std.mem.eql(u8, version, @import("builtin").zig_version_string))
        return error.WrongCompiler;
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
    const after = try verifySource(init, scratch, null);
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
    const status = process.begin(init) catch |err| return process.diagnose(init.io, err);
    if (status) |code| return code;
    measure(init) catch |err| return process.diagnose(init.io, err);
    return 0;
}

fn measure(init: std.process.Init) !void {
    const scratch = try temporary(init.arena.allocator(), init.io, init.environ_map);
    const report = sample(init, scratch);
    Dir.cwd().deleteTree(init.io, scratch) catch |err| process.cleanupFailed(scratch, err);
    const cleanup = process.finish();
    const bytes = try report;
    try cleanup;
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.print("{s}\n", .{bytes});
    try out.interface.flush();
}
