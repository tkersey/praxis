const std = @import("std");
const Text = []const u8;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const command = [_]Text{ "zig", "build", "bench-context", "-Doptimize=ReleaseSafe" };
pub const manifest = "test/reference/measurement.v1.json";

const ids: [256]u8 = std.simd.iota(u8, 256);
const Family = struct { name: Text, controls: u8, tables: []const u8 };
const families = [_]Family{
    .{ .name = "193", .controls = 2, .tables = &.{193} },
    .{ .name = "193,59", .controls = 2, .tables = &.{ 193, 59 } },
    .{ .name = "pure", .controls = 1, .tables = ids[0..4] },
    .{ .name = "full", .controls = 2, .tables = &ids },
};
const phases = [_]Text{
    "compile_ns", "admit_ns",         "push_ns",
    "freeze_ns",  "first_restore_ns", "restore_finish_ns",
};
const counters = [_]Text{
    "raw_states",    "raw_edges", "rounds",      "open",           "states",       "edges",
    "runtime_bytes", "cut_bytes", "proof_bytes", "frontier_bytes", "compile_work",
};
const history = .{
    .prefix = "bab",
    .padding_letter = "a",
    .pushes = 65_536,
    .restore_finish_trials = 4096,
    .selector_order = "round_robin_from_zero",
};

fn field(v: Value, key: Text) !Value {
    if (v != .object) return error.ExpectedObject;
    return v.object.get(key) orelse error.MissingField;
}

fn is(v: Value, s: Text) bool {
    return v == .string and std.mem.eql(u8, v.string, s);
}

// Compare JSON primitives without coercing quoted numbers, floats or booleans.
fn require(obj: Value, expected: anytype) !void {
    inline for (@typeInfo(@TypeOf(expected)).@"struct".field_names) |name| {
        const value = try field(obj, name);
        const want = @field(expected, name);
        const matches = switch (@typeInfo(@TypeOf(want))) {
            .int, .comptime_int => value == .integer and value.integer == want,
            .bool => value == .bool and value.bool == want,
            .null => value == .null,
            .pointer => is(value, want),
            else => @compileError("expected a scalar"),
        };
        if (!matches) return error.InconsistentMeasurement;
    }
}

fn validate(arena: Allocator, w: Value) !void {
    try require(w, .{
        .version = 1,
        .profile = "finite",
        .generator = try std.mem.join(arena, " ", &command),
        .seed = null,
        .concurrency = 1,
    });
    const order = try field(w, "order");
    if (order != .array or order.array.items.len != families.len) return error.WrongOrder;
    for (order.array.items, families) |name, family|
        if (!is(name, family.name)) return error.WrongOrder;
    const h = try field(w, "history");
    try require(h, history);
    if (h.object.count() != @typeInfo(@TypeOf(history)).@"struct".field_names.len)
        return error.UnknownHistory;
    const timings = try field(w, "phases");
    if (timings != .object or timings.object.count() != phases.len) return error.WrongPhases;
    for (phases) |key| {
        const description = try field(timings, key);
        if (description != .string or description.string.len == 0) return error.MissingPhase;
    }
}

// Validate the parsed value, then embed the same complete JSON document.
// Re-encoding the dynamic tree can round numbers and recurse through
// extensions that the benchmark doesn't interpret. Both views live in arena.
const Document = struct {
    bytes: Text,
    value: Value,

    fn parse(arena: Allocator, bytes: Text) !Document {
        const value = try std.json.parseFromSliceLeaky(Value, arena, bytes, .{});
        return .{ .bytes = bytes, .value = value };
    }

    pub fn jsonStringify(self: Document, out: *std.json.Stringify) !void {
        try out.print("{s}", .{self.bytes});
    }
};

pub fn load(arena: Allocator, io: std.Io, dir: std.Io.Dir) !Document {
    const bytes = try dir.readFileAlloc(io, manifest, arena, .limited(1 << 20));
    const w = try Document.parse(arena, bytes);
    try validate(arena, w.value);
    return w;
}

// Expand each table number in base 2*controls, then scan the source word
// directly. No compiled state, transition or saved image is consulted.
fn accepts(controls: u8, table: u8) bool {
    const radix = 2 * controls;
    var digits = table;
    var rules: [4]u8 = undefined;
    for (rules[0..radix]) |*rule| {
        rule.* = digits % radix;
        digits /= radix;
    }
    var state: u8 = 0;
    var count: usize = 0;
    for (0..history.pushes) |i| {
        const letter = if (i < history.prefix.len) history.prefix[i] else history.padding_letter[0];
        const rule = rules[(letter - 'a') * controls + state];
        count += @intFromBool(rule >= controls);
        state = rule % controls;
    }
    return count >= 2;
}

fn sample(row: Value, family: Family, zig: Text) !void {
    try require(row, history);
    try require(row, .{
        .version = 1,
        .zig = zig,
        .mode = "safe",
        .program = "Praxis/LateMatch/1",
        .family = family.name,
        .controls = family.controls,
        .classifiers = family.tables.len,
        .first_selector = 0,
    });
    for ([_]Text{ "binding", "runtime_digest" }) |key| {
        const hex = try field(row, key);
        if (hex != .string or hex.string.len != 64 or
            std.mem.findNone(u8, hex.string, "0123456789abcdef") != null)
            return error.InvalidDigest;
    }
    for (counters) |key| {
        const n = try field(row, key);
        if (n != .integer or n.integer < 0) return error.InvalidCounter;
    }
    for (phases) |key| {
        const ns = try field(row, key);
        if (ns != .integer or ns.integer < 0 or ns.integer > std.math.maxInt(u53))
            return error.InvalidDuration;
    }
    var measured: usize = 0;
    for (row.object.keys()) |key| {
        if (std.mem.endsWith(u8, key, "_ns")) measured += 1;
    }
    if (measured != phases.len) return error.WrongPhases;

    const trials = history.restore_finish_trials;
    const rounds = trials / family.tables.len;
    const remaining = trials % family.tables.len;
    var accepted: usize = 0;
    for (family.tables, 0..) |table, index| {
        const answer = accepts(family.controls, table);
        if (index == 0) try require(row, .{ .first_answer = answer });
        if (answer) accepted += rounds + @as(usize, @intFromBool(index < remaining));
    }
    try require(row, .{ .accepted = accepted });
}

pub fn check(arena: Allocator, workload: Value, zig_version: Text, output: Text) ![]const Document {
    try validate(arena, workload);
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, output, " \t\r\n"), '\n');
    const rows = try arena.alloc(Document, families.len);
    for (families, rows) |family, *row| {
        row.* = try Document.parse(arena, lines.next() orelse return error.MissingSample);
        try sample(row.value, family, zig_version);
        const target = try field(row.value, "target");
        if (target != .string or target.string.len == 0 or
            !is(try field(rows[0].value, "target"), target.string))
            return error.InconsistentTarget;
    }
    if (lines.next() != null) return error.UnexpectedSample;
    return rows;
}

test "changing the generator, seed, concurrency or execution history invalidates the manifest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try @import("fixture.zig").source();
    defer root.close(std.testing.io);
    var w = (try load(a, std.testing.io, root)).value;
    for ([_]Text{ "generator", "seed", "concurrency" }) |key| {
        const slot = w.object.getPtr(key).?;
        const saved = slot.*;
        slot.* = if (saved == .string) .{ .string = "apps/demo.zig" } else .{ .integer = 2 };
        try std.testing.expectError(error.InconsistentMeasurement, validate(a, w));
        slot.* = saved;
    }
    w.object.get("history").?.object.getPtr("prefix").?.* = .{ .string = "aba" };
    try std.testing.expectError(error.InconsistentMeasurement, validate(a, w));
}

fn sampleLines(a: Allocator) ![families.len]Text {
    const hex: Text = &@as([64]u8, @splat('a'));
    var lines: [families.len]Text = undefined;
    for (&lines, families, [_]usize{ 0, 2048, 3072, 3184 }) |*line, f, total| {
        line.* = try std.json.Stringify.valueAlloc(a, .{
            .version = 1,
            .zig = "pin",
            .mode = "safe",
            .target = "host",
            .program = "Praxis/LateMatch/1",
            .family = f.name,
            .controls = f.controls,
            .classifiers = f.tables.len,
            .binding = hex,
            .runtime_digest = hex,
            .raw_states = 6,
            .raw_edges = 18,
            .rounds = 4,
            .open = 5,
            .states = 6,
            .edges = 18,
            .runtime_bytes = 280,
            .cut_bytes = 126,
            .proof_bytes = 176,
            .frontier_bytes = 299,
            .compile_work = 734,
            .prefix = "bab",
            .padding_letter = "a",
            .pushes = 65536,
            .restore_finish_trials = 4096,
            .selector_order = "round_robin_from_zero",
            .first_selector = 0,
            .first_answer = false,
            .accepted = total,
            .compile_ns = 1,
            .admit_ns = 2,
            .push_ns = 3,
            .freeze_ns = 4,
            .first_restore_ns = 5,
            .restore_finish_ns = 6,
        }, .{});
    }
    return lines;
}

test "literal replay rejects a false first result or total for every family" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try @import("fixture.zig").source();
    defer root.close(std.testing.io);
    const document = try load(a, std.testing.io, root);
    const w = document.value;
    var lines = try sampleLines(a);
    const extension = "\"detail\":" ++ @as([256]u8, @splat('[')) ++
        "1.000000000000000001" ++ @as([256]u8, @splat(']'));
    lines[3] = try std.mem.concat(a, u8, &.{ "{", extension, ",", lines[3][1..] });
    const records = try check(a, w, "pin", try std.mem.join(a, "\n", &lines));
    const report = try std.json.Stringify.valueAlloc(a, .{
        .workload = document,
        .samples = records,
    }, .{});
    try std.testing.expect(std.mem.find(u8, report, extension) != null);
    try std.testing.expect(std.mem.find(u8, report, document.bytes) != null);
    var rows: [families.len]Value = undefined;
    for (&rows, records) |*row, record| row.* = record.value;
    for (rows, families) |row, family| {
        for ([_]Text{
            "first_answer", "accepted",    "first_selector",
            "controls",     "classifiers", "program",
        }) |key| {
            const ptr = row.object.getPtr(key).?;
            const saved = ptr.*;
            ptr.* = switch (saved) {
                .integer => |v| .{ .integer = v + 1 },
                .bool => |v| .{ .bool = !v },
                else => .{ .string = "another program" },
            };
            try std.testing.expectError(error.InconsistentMeasurement, sample(row, family, "pin"));
            ptr.* = saved;
        }
    }
    rows[0].object.getPtr("compile_ns").?.* = .{ .integer = -1 };
    rows[1].object.getPtr("compile_work").?.* = .{ .string = "734" };
    var missing = rows[2];
    try std.testing.expect(missing.object.swapRemove("push_ns"));
    try std.testing.expectError(error.InvalidDuration, sample(rows[0], families[0], "pin"));
    try std.testing.expectError(error.InvalidCounter, sample(rows[1], families[1], "pin"));
    try std.testing.expectError(error.MissingField, sample(missing, families[2], "pin"));
    try std.testing.expectError(error.InconsistentMeasurement, check(a, w, "other", lines[0]));
    try std.testing.expectError(error.MissingSample, check(a, w, "pin", lines[0]));
    try std.testing.expectError(error.InconsistentMeasurement, check(a, w, "pin", lines[1]));
}
