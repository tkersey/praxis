const std = @import("std");
const os = @import("builtin").os.tag;
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Environment = struct {
    cpu: ?Text,
    logical_cpus: ?usize,
    memory_bytes: u64,
    os: Text,
    release: Text,
    external_limits: Text,
    zig: Text,
    zig_lib_dir: ?Text,
    zig_libc: ?Text,
    filesystem_type: u64,
};

pub fn describe(
    arena: Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    dir: Text,
    zig_version: Text,
) !Environment {
    const uname = std.posix.uname();
    const limits = env.get("PRAXIS_RESOURCE_LIMITS") orelse "unspecified";
    if (!std.unicode.utf8ValidateSlice(limits)) return error.InvalidResourceLimits;
    return .{
        .cpu = try model(arena, io),
        .logical_cpus = logicalCpus(arena, io),
        .memory_bytes = try std.process.totalSystemMemory(),
        .os = if (os == .macos) "darwin" else @tagName(os),
        .release = try arena.dupe(u8, std.mem.sliceTo(&uname.release, 0)),
        .external_limits = limits,
        .zig = zig_version,
        .zig_lib_dir = env.get("ZIG_LIB_DIR"),
        .zig_libc = env.get("ZIG_LIBC"),
        .filesystem_type = try filesystemType(dir),
    };
}

fn logicalCpus(arena: Allocator, io: std.Io) ?usize {
    if (os == .macos) {
        const count = std.Thread.getCpuCount() catch return null;
        return if (count == 0) null else count;
    }
    // Linux affinity and libc CPU counts can describe only the caller's allowed set.
    const online = std.Io.Dir.cwd().readFileAlloc(
        io,
        "/sys/devices/system/cpu/online",
        arena,
        .limited(64 * 1024),
    ) catch return null;
    return onlineCount(online);
}

// Kernel cpulists are sorted, disjoint, inclusive ranges. Require a complete line.
fn onlineCount(online: Text) ?usize {
    const list = std.mem.cutSuffix(u8, online, "\n") orelse return null;
    if (std.mem.findNone(u8, list, "0123456789,-") != null) return null;
    var ranges = std.mem.splitScalar(u8, list, ',');
    var count: usize = 0;
    var next: usize = 0;
    while (ranges.next()) |range| {
        var ends = std.mem.splitScalar(u8, range, '-');
        const first: usize = std.fmt.parseUnsigned(u32, ends.next().?, 10) catch return null;
        const last: usize = if (ends.next()) |end|
            std.fmt.parseUnsigned(u32, end, 10) catch return null
        else
            first;
        if (ends.next() != null or first < next or last < first) return null;
        next = last + 1;
        count += next - first;
    }
    return count;
}

test "Linux host CPU count allows gaps and rejects partial or overlapping lists" {
    try std.testing.expectEqual(1, onlineCount("2\n"));
    try std.testing.expectEqual(3, onlineCount("0-1,3\n"));
    try std.testing.expectEqual(7, onlineCount("2,4-7,10-11\n"));
    for ([_]Text{
        "",      "\n",           "0-1",   "0-1,\n",    "1-\n",  "0-3-5\n",
        "1_0\n", "4294967296\n", "2-1\n", "0-3,3-5\n", "4,0\n", "0\n1\n",
    }) |bad|
        try std.testing.expectEqual(null, onlineCount(bad));
}

fn model(arena: Allocator, io: std.Io) !?Text {
    var buf: [4096]u8 = undefined;
    const name = if (os == .macos) blk: {
        var size: usize = buf.len;
        if (std.c.sysctlbyname("machdep.cpu.brand_string", &buf, &size, null, 0) != 0) return null;
        break :blk std.mem.sliceTo(buf[0..size], 0);
    } else blk: {
        const info = std.Io.Dir.cwd().readFile(io, "/proc/cpuinfo", &buf) catch return null;
        var lines = std.mem.splitScalar(u8, info, '\n');
        while (lines.next()) |line| {
            const sep = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line[0..sep], " \t"), "model name"))
                break :blk std.mem.trim(u8, line[sep + 1 ..], " \t");
        }
        return null;
    };
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) return null;
    return try arena.dupe(u8, name);
}

extern "c" fn getattrlist(
    path: [*:0]const u8,
    attrs: *const [6]u32,
    buffer: *[2]u32,
    size: usize,
    flags: c_uint,
) c_int;

fn filesystemType(dir: Text) !u64 {
    const path = try std.posix.toPosixPath(dir);
    if (os == .macos) {
        // sys/attr.h: five bitmaps, requesting ATTR_VOL_INFO | ATTR_VOL_FSTYPE.
        const attrs = [6]u32{ 5, 0, 0x80000001, 0, 0, 0 };
        var result: [2]u32 = undefined;
        if (getattrlist(&path, &attrs, &result, @sizeOf(@TypeOf(result)), 0) != 0 or result[0] != 8)
            return error.UnknownFilesystem;
        return result[1];
    }
    const arch = @import("builtin").cpu.arch;
    if (os != .linux or (arch != .x86_64 and arch != .aarch64) or @sizeOf(usize) != 8)
        @compileError("benchmark metadata requires macOS or 64-bit x86/Arm Linux");
    // Linux asm-generic/statfs.h has 15 native words, f_type first.
    const linux = std.os.linux;
    var info: [15]usize = undefined;
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr(&path), @intFromPtr(&info))) != .SUCCESS)
        return error.UnknownFilesystem;
    return info[0];
}

pub fn timestamp(arena: Allocator, io: std.Io) !Text {
    return iso8601(arena, std.Io.Timestamp.now(io, .real).toMilliseconds());
}

fn iso8601(arena: Allocator, millis: i64) !Text {
    // The diagnostic format carries a four-digit year and UTC milliseconds.
    if (millis < 0 or millis >= 253_402_300_800_000) return error.InvalidTimestamp;
    const ms: u64 = @intCast(millis);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const year = epoch.getEpochDay().calculateYearDay();
    const date = year.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year.year,              date.month.numeric(),      date.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
        ms % 1000,
    });
}

test "sample preserves Zig overrides as null, strings or raw path bytes" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("ZIG_LIBC", "");
    const initial = try describe(arena, std.testing.io, &env, ".", "test");
    const defaults = try std.json.Stringify.valueAlloc(arena, initial, .{});
    try std.testing.expect(std.mem.find(u8, defaults, "\"zig_lib_dir\":null") != null);
    try std.testing.expect(std.mem.find(u8, defaults, "\"zig_libc\":\"\"") != null);

    try env.put("ZIG_LIB_DIR", "/work/link/../lib");
    try env.put("ZIG_LIBC", "/\xff");
    const selected = try describe(arena, std.testing.io, &env, ".", "test");
    const json = try std.json.Stringify.valueAlloc(arena, selected, .{});
    try std.testing.expect(std.mem.find(u8, json, "\"zig_lib_dir\":\"/work/link/../lib\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"zig_libc\":[47,255]") != null);
}

test "sample describes the actual filesystem and resource declaration" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var env = std.process.Environ.Map.init(arena);
    try env.put("PRAXIS_RESOURCE_LIMITS", "single task");
    const host = try describe(arena, std.testing.io, &env, ".", "test");
    try std.testing.expectEqualStrings("single task", host.external_limits);
    try std.testing.expect(host.release.len > 0 and host.memory_bytes > 0);
    try env.put("PRAXIS_RESOURCE_LIMITS", "\xff");
    try std.testing.expectError(
        error.InvalidResourceLimits,
        describe(arena, std.testing.io, &env, ".", "test"),
    );
    try std.testing.expectError(error.UnknownFilesystem, filesystemType(""));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.007Z", try iso8601(arena, 7));
    try std.testing.expectEqualStrings(
        "9999-12-31T23:59:59.999Z",
        try iso8601(arena, 253_402_300_799_999),
    );
}
