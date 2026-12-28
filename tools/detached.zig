const Run = @This();
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

arena: Allocator,
gpa: Allocator,
io: Io,
args: []const []const u8,
streams: Io.Dir,
cwd: Io.Dir,

pub fn main(process: std.process.Init) !void {
    const summary = try verify(process);
    try Io.File.stdout().writeStreamingAll(process.io, summary);
}

fn verify(process: std.process.Init) ![]const u8 {
    const arena = process.arena.allocator();
    const io = process.io;
    const argv = try process.minimal.args.toSlice(arena);
    if (argv.len < 2) return error.InvalidArguments;
    const Suite = enum { amendments, protocol, round, scope, questions };
    const suite = std.meta.stringToEnum(Suite, argv[1]) orelse return error.InvalidSuite;
    const args = try arena.alloc([]const u8, argv.len - 2);
    for (args, argv[2..]) |*arg, path| arg.* = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);

    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const name = try std.fmt.allocPrint(arena, "praxis-{x}", .{nonce});
    const dir = process.environ_map.get("TMPDIR") orelse "";
    const tmp = if (dir.len == 0) "/tmp" else dir;
    const parent = try Io.Dir.cwd().openDir(io, tmp, .{});
    defer parent.close(io);
    try parent.createDir(io, name, .fromMode(0o700));
    errdefer parent.deleteTree(io, name) catch |err|
        std.debug.print("remove {s}/{s}: {t}\n", .{ tmp, name, err });
    const streams = try parent.openDir(io, name, .{});
    defer streams.close(io);
    try streams.createDir(io, "work", .fromMode(0o700));
    const summary = result: {
        const cwd = try streams.openDir(io, "work", .{ .iterate = true });
        defer cwd.close(io);
        var context: Run = .{
            .arena = arena,
            .gpa = process.gpa,
            .io = io,
            .args = args,
            .streams = streams,
            .cwd = cwd,
        };
        break :result switch (suite) {
            .amendments => try @import("amendments.zig").compare(&context),
            .questions => try @import("questions.zig").compare(&context),
            .scope => try @import("scope.zig").compare(&context),
            .round => try @import("round.zig").compare(&context),
            .protocol => try @import("protocol.zig").compare(&context),
        };
    };
    try streams.deleteDir(io, "work");
    try parent.deleteDir(io, name);
    return summary;
}

inline fn wireTypes(comptime T: type, value: std.json.Value) !void {
    switch (@typeInfo(T)) {
        .int => {
            if (value != .number_string) return error.ExpectedInteger;
            if (!std.json.isNumberFormattedLikeAnInteger(value.number_string))
                return error.ExpectedInteger;
        },
        .@"enum" => {
            if (value != .string or std.meta.stringToEnum(T, value.string) == null)
                return error.ExpectedName;
        },
        .optional => |info| if (value != .null) try wireTypes(info.child, value),
        .@"struct" => |info| {
            if (value != .object) return error.ExpectedObject;
            inline for (info.field_names, info.field_types) |name, Field| {
                if (value.object.get(name)) |item| try wireTypes(Field, item);
            }
        },
        inline .array, .pointer => |info| {
            if (T == []const u8) {
                if (value != .string) return error.ExpectedString;
                return;
            }
            if (value != .array) return error.ExpectedArray;
            for (value.array.items) |item| try wireTypes(info.child, item);
        },
        .bool => {},
        else => @compileError("unsupported report type " ++ @typeName(T)),
    }
}

pub fn parse(r: *const Run, comptime T: type, bytes: []const u8) !T {
    const tree = try std.json.parseFromSlice(std.json.Value, r.gpa, bytes, .{
        .parse_numbers = false,
    });
    defer tree.deinit();
    try wireTypes(T, tree.value);
    return std.json.parseFromValueLeaky(T, r.arena, tree.value, .{});
}

pub fn hex(r: *const Run, bytes: []const u8) ![]const u8 {
    return std.fmt.allocPrint(r.arena, "{x}", .{bytes});
}

pub fn run(r: *const Run, argv: []const []const u8, input: []const u8) ![]const u8 {
    return r.execute(argv, input, null);
}

pub fn reject(
    r: *const Run,
    argv: []const []const u8,
    input: []const u8,
    comptime reason: []const u8,
) !void {
    _ = try r.execute(argv, input, "error: " ++ reason ++ "\n");
}

fn read(r: *const Run, allocator: Allocator, file: Io.File) ![]const u8 {
    const n = std.math.cast(usize, try file.length(r.io)) orelse return error.FileTooBig;
    const bytes = try allocator.alloc(u8, n);
    errdefer allocator.free(bytes);
    if (try file.readPositionalAll(r.io, bytes, 0) != n) return error.EndOfStream;
    return bytes;
}

pub fn requireEmpty(r: *const Run) !void {
    var entries = r.cwd.iterate();
    if (try entries.next(r.io) != null) return error.ChildLeftFiles;
}

fn execute(
    r: *const Run,
    argv: []const []const u8,
    input: []const u8,
    rejection: ?[]const u8,
) ![]const u8 {
    const result = try r.capture(argv, input, rejection);
    try r.streams.deleteFile(r.io, "in");
    try r.streams.deleteFile(r.io, "out");
    try r.streams.deleteFile(r.io, "err");
    return result;
}

fn capture(
    r: *const Run,
    argv: []const []const u8,
    input: []const u8,
    rejection: ?[]const u8,
) ![]const u8 {
    const options = Io.Dir.CreateFileOptions{ .read = true, .exclusive = true };
    const stdin = try r.streams.createFile(r.io, "in", options);
    defer stdin.close(r.io);
    try stdin.writePositionalAll(r.io, input, 0);
    const stdout = try r.streams.createFile(r.io, "out", options);
    defer stdout.close(r.io);
    const stderr = try r.streams.createFile(r.io, "err", options);
    defer stderr.close(r.io);

    var child = try std.process.spawn(r.io, .{
        .argv = argv,
        .cwd = .{ .dir = r.cwd },
        .stdin = .{ .file = stdin },
        .stdout = .{ .file = stdout },
        .stderr = .{ .file = stderr },
    });
    defer child.kill(r.io);
    const term = try child.wait(r.io);
    try r.requireEmpty();
    if (rejection == null and term.success()) return r.read(r.arena, stdout);

    const diagnostic = try r.read(r.gpa, stderr);
    defer r.gpa.free(diagnostic);
    if (rejection) |expected| {
        if (term == .exited and term.exited == 1 and
            try stdout.length(r.io) == 0 and std.mem.startsWith(u8, diagnostic, expected))
        {
            return "";
        }
    }
    std.debug.print("{s} {f}\n{s}\n", .{ argv[0], term, diagnostic });
    return error.UnexpectedChildResult;
}
