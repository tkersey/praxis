// A fixture may support several observations. Count each comparison once,
// but verify every shared Protean fixture at both revisions.
const std = @import("std");
const checkout = @import("checkout.zig");
const workload = @import("workload.zig");
const mem = std.mem;
const Text = []const u8;
const Value = std.json.Value;
const Dir = std.Io.Dir;
const names = [_]Text{ "horos", "kosmos", "original", "updated" };
const Source = struct { pin: Text, fixtures: []const Text };
const Inventory = struct { sources: [names.len]Source, count: usize };

fn field(object: Value, key: Text, kind: std.meta.Tag(Value)) !Value {
    errdefer std.log.info("Expected {s} field {s}", .{ @tagName(kind), key });
    if (object != .object) return error.ExpectedObject;
    const value = object.object.get(key) orelse return error.MissingField;
    if (value != kind) return error.WrongType;
    return value;
}

fn text(object: Value, key: Text) !Text {
    const s = (try field(object, key, .string)).string;
    // Space separators and line breaks alone cannot describe an observation.
    var chars = (try std.unicode.Utf8View.init(s)).iterator();
    while (chars.nextCodepoint()) |c| switch (c) {
        9...13, 32, 0xa0, 0x1680, 0x2000...0x200a => continue,
        0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => continue,
        else => return s,
    };
    std.log.info("Blank description in {s}", .{key});
    return error.EmptyText;
}

fn manifest(arena: mem.Allocator, io: std.Io, root: Dir, comptime name: Text) !Value {
    errdefer std.log.info("Reading {s} manifest", .{name});
    const path = "test/reference/" ++ name ++ ".v1.json";
    const bytes = try root.readFileAlloc(io, path, arena, .limited(1 << 20));
    const value = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
    if ((try field(value, "version", .integer)).integer != 1) return error.WrongVersion;
    return value;
}

const lower = "abcdefghijklmnopqrstuvwxyz0123456789_";
fn assumptions(io: std.Io, root: Dir, data: Value, zig: Text, profile: Text) !void {
    if (!mem.eql(u8, try text(data, "zig"), zig)) return error.WrongZig;
    if (!mem.eql(u8, try text(data, "profile"), profile)) return error.WrongProfile;
    for ([_]Text{ "inputs", "observers", "identity", "ownership", "limits", "effects" }) |key|
        _ = try text(data, key);
    const controls = try field(data, "controls", .object);
    if (controls.object.count() == 0) return error.NoControls;
    const prefix = "test/cases/";
    const suffix = ".zig";
    for (controls.object.keys()) |path| {
        errdefer std.log.info("Checking control {s}", .{path});
        _ = try text(controls, path);
        if (!mem.startsWith(u8, path, prefix) or !mem.endsWith(u8, path, suffix) or
            path.len <= prefix.len + suffix.len) return error.InvalidControl;
        const stem = path[prefix.len .. path.len - suffix.len];
        if (mem.findNone(u8, stem, lower) != null) return error.InvalidControl;
        if ((try root.statFile(io, path, .{})).kind != .file) return error.InvalidControl;
    }
}

const Ids = std.StringHashMapUnmanaged(void);
fn fixtures(arena: mem.Allocator, ids: *Ids, data: Value, name: Text) ![]const Text {
    const rows = (try field(data, name, .array)).array.items;
    if (rows.len == 0) return error.NoComparisons;
    const paths = try arena.alloc(Text, rows.len);
    for (rows, paths) |row, *path| {
        const id = try text(row, "id");
        errdefer std.log.info("Checking comparison {s}", .{id});
        if ((try ids.getOrPut(arena, id)).found_existing) return error.DuplicateId;
        for ([_]Text{ "caller", "observation", "command", "praxis", "gap" }) |key|
            _ = try text(row, key);
        path.* = try text(row, "fixture");
        if (mem.findNone(u8, path.*, lower ++ "ABCDEFGHIJKLMNOPQRSTUVWXYZ./-") != null)
            return error.InvalidFixture;
        var parts = mem.splitScalar(u8, path.*, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, ".."))
                return error.InvalidFixture;
        }
    }
    return paths;
}

fn inventory(arena: mem.Allocator, data: Value) !Inventory {
    if (!mem.eql(u8, try text(data, "disposition"), "open")) return error.WrongDisposition;
    const revisions = try field(data, "revisions", .object);
    if (revisions.object.count() != names.len) return error.RevisionNames;
    const protean = try field(data, "protean", .object);
    var ids: Ids = .empty;
    const shared = try fixtures(arena, &ids, protean, "shared");
    var sources: [names.len]Source = undefined;
    for (names, &sources, 0..) |name, *source, i| {
        const pin = try text(revisions, name);
        if (pin.len != 40 or mem.findNone(u8, pin, "0123456789abcdef") != null)
            return error.InvalidRevision;
        for (sources[0..i]) |other| if (mem.eql(u8, pin, other.pin)) return error.DuplicateRevision;
        const is_protean = i >= 2;
        const paths = try fixtures(arena, &ids, if (is_protean) protean else data, name);
        source.* = .{
            .pin = pin,
            .fixtures = if (is_protean) try mem.concat(arena, Text, &.{ shared, paths }) else paths,
        };
    }
    return .{ .sources = sources, .count = ids.count() };
}

fn load(arena: mem.Allocator, io: std.Io, root: Dir) !Inventory {
    const zig = try root.readFileAlloc(io, ".zigversion", arena, .limited(128));
    const sample = try workload.load(arena, io, root);
    try assumptions(
        io,
        root,
        try manifest(arena, io, root, "assumptions"),
        mem.trim(u8, zig, &std.ascii.whitespace),
        try text(sample.value, "profile"),
    );
    return inventory(arena, try manifest(arena, io, root, "comparison"));
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const dirs = (try init.minimal.args.toSlice(arena))[1..];
    if (dirs.len != 0 and dirs.len != names.len) return error.ExpectedHorosKosmosOriginalUpdated;
    const checks = try load(arena, init.io, .cwd());
    var buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    if (dirs.len != 0) {
        for (dirs, names, checks.sources) |dir, name, source| {
            errdefer std.debug.print("Checking {s} in {s}\n", .{ name, dir });
            const actual = try checkout.verify(
                arena,
                init.io,
                init.environ_map,
                dir,
                source.fixtures,
                @import("reference_process.zig").verifier,
                .caller,
            );
            if (!mem.eql(u8, actual.commit, source.pin)) return error.WrongRevision;
            try out.interface.print("{s} {s} {d} fixture references verified\n", .{
                name, source.pin, source.fixtures.len,
            });
        }
    }
    const status = if (dirs.len == 0)
        "No reference checkouts supplied."
    else
        "Reference results require separate runs.";
    try out.interface.print("{d} open comparisons. {s}\n", .{ checks.count, status });
    try out.interface.flush();
}

test "inventory counts a shared observation once and checks its fixture twice" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const root = try @import("fixture.zig").source();
    defer root.close(t.io);
    const checks = try load(arena, t.io, root);
    const data = try manifest(arena, t.io, root, "comparison");
    const shared = data.object.get("protean").?.object.get("shared").?.array.items;
    var total: usize = 0;
    for (checks.sources) |source| total += source.fixtures.len;
    try t.expectEqual(checks.count + shared.len, total);
    for (checks.sources[2..]) |source| {
        for (shared, 0..) |row, i|
            try t.expectEqualStrings(row.object.get("fixture").?.string, source.fixtures[i]);
    }

    const pins = &data.object.getPtr("revisions").?.object;
    const original = pins.get("original").?;
    try pins.put(arena, "previous", original);
    try t.expectError(error.RevisionNames, inventory(arena, data));
    try t.expect(pins.swapRemove("previous"));
    const updated = pins.getPtr("updated").?;
    const saved = updated.*;
    updated.* = original;
    try t.expectError(error.DuplicateRevision, inventory(arena, data));
    updated.* = .{ .string = "HEAD" };
    try t.expectError(error.InvalidRevision, inventory(arena, data));
    updated.* = saved;

    const row = &data.object.get("horos").?.array.items[0].object;
    const id = row.getPtr("id").?;
    const old_id = id.*;
    id.* = shared[0].object.get("id").?;
    try t.expectError(error.DuplicateId, inventory(arena, data));
    id.* = old_id;
    for ([_]Text{ "../one.zig", "test/../one.zig", "/one.zig", "one\x00.zig" }) |path| {
        row.getPtr("fixture").?.* = .{ .string = path };
        try t.expectError(error.InvalidFixture, inventory(arena, data));
    }
}

test "each control and assumption requires a nonempty description" {
    const t = std.testing;
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const root = try @import("fixture.zig").source();
    defer root.close(t.io);
    var data = try manifest(arena, t.io, root, "assumptions");
    const zig = @import("builtin").zig_version_string;
    try assumptions(t.io, root, data, zig, "finite");
    const control = &data.object.getPtr("controls").?.object.values()[0];
    const saved = control.*;
    control.* = .{ .object = .empty };
    try t.expectError(error.WrongType, assumptions(t.io, root, data, zig, "finite"));
    control.* = saved;
    for ([_]Text{ "inputs", "observers", "identity", "ownership", "limits", "effects" }) |key| {
        const old = data.object.fetchSwapRemove(key).?.value;
        try t.expectError(error.MissingField, assumptions(t.io, root, data, zig, "finite"));
        try data.object.put(arena, key, .{ .string = " \t\u{2000}" });
        try t.expectError(error.EmptyText, assumptions(t.io, root, data, zig, "finite"));
        try data.object.put(arena, key, old);
    }
    try assumptions(t.io, root, data, zig, "finite");
}
