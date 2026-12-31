const std = @import("std");
const check = @import("check");
const data = @import("praxis_data");
const g = @import("guest.zig");
const cut = @import("trial.zig");
const catalog = data.catalog;
const wire = data.envelope;
const Allocator = std.mem.Allocator;
const Program = check.context.CheckedProgram;
const header = wire.header_size;
const head_len = 2 + 32 + 2 * (6 + 32) + 8;
const tail_len = 2 + 8 + 1 + 6 * 8 + 8 + 2 + 3 * 8;
const overhead = header + head_len + tail_len;
const capacities = .{ "frames", "values", "closures", "cells", "records", "limbs" };

const Command = struct {
    identity: u64,
    answer: bool,
    capacity: g.Capacity,
    initial_epoch: u64,
};

const Endpoint = struct {
    guest: cut.ExpectedPoint,
    engine: [32]u8,
    command: Command,
    steps: u64,
    epoch: u64,
};

const State = struct {
    alloc: Allocator,
    storage: []u8,
    guest: []const u8,
    source: *cut.Restored,
    branch: *g.Dialog,
    point: Endpoint,
    phase: enum { private, boundary, borrowed, failed } = .private,
};

fn engine() [32]u8 {
    const body = catalog.bit_engine;
    return wire.digest(&wire.prefix(.catalog, body.len), &body);
}

fn prefix(runtime: check.Identity, size: usize) ![head_len]u8 {
    var buf: [head_len]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try out.writeInt(u16, catalog.open_profile, .little);
    try out.writeAll(&runtime.binding);
    for ([_]catalog.Kind{ .runtime, .catalog }, [_][32]u8{ runtime.digest, engine() }) |kind, id| {
        try out.writeInt(u16, @backingInt(kind), .little);
        try out.writeInt(u16, catalog.version, .little);
        try out.writeInt(u16, catalog.open_profile, .little);
        try out.writeAll(&id);
    }
    try out.writeInt(u64, size, .little);
    std.debug.assert(out.end == buf.len);
    return buf;
}

fn suffix(point: Endpoint) ![tail_len]u8 {
    const command = point.command;
    var buf: [tail_len]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try out.writeInt(u16, @backingInt(catalog.EngineCommand.bit_reply), .little);
    try out.writeInt(u64, command.identity, .little);
    try out.writeByte(@intFromBool(command.answer));
    inline for (capacities) |name| {
        try out.writeInt(u64, @field(command.capacity, name), .little);
    }
    try out.writeInt(u64, command.initial_epoch, .little);
    try out.writeInt(u16, @backingInt(catalog.EngineDelta.replay), .little);
    try out.writeInt(u64, point.steps, .little);
    try out.writeInt(u64, point.epoch, .little);
    try out.writeInt(u64, 0, .little);
    std.debug.assert(out.end == buf.len);
    return buf;
}

fn decode(tail: []const u8, guest: cut.ExpectedPoint) !Endpoint {
    var r = std.Io.Reader.fixed(tail);
    _ = try r.takeInt(u16, .little);
    const id = try r.takeInt(u64, .little);
    const answer = try r.takeByte();
    var cap: g.Capacity = undefined;
    inline for (capacities) |name| {
        const size = try r.takeInt(u64, .little);
        @field(cap, name) = std.math.cast(usize, size) orelse return error.TooLarge;
    }
    const start = try r.takeInt(u64, .little);
    _ = try r.takeInt(u16, .little);
    const n = try r.takeInt(u64, .little);
    const point = Endpoint{
        .guest = guest,
        .engine = engine(),
        .command = .{
            .identity = id,
            .answer = answer == 1,
            .capacity = cap,
            .initial_epoch = start,
        },
        .steps = n,
        .epoch = try std.math.add(u64, start, n),
    };
    if (!std.mem.eql(u8, tail, &try suffix(point))) return error.Malformed;
    return point;
}

pub const Cursor = opaque {
    pub const Input = Command;
    pub const ExpectedPoint = struct { endpoint: Endpoint, digest: [32]u8 };
    pub const Limits = struct {
        guest: cut.Limits = .{},
        max_bytes: usize = 64 << 20,
        max_steps: u64 = 1 << 22,
        replay_fuel: ?*usize = null,
    };

    pub const Snapshot = struct {
        alloc: Allocator,
        bytes: []const u8,
        point: ExpectedPoint,

        pub fn deinit(self: Snapshot) void {
            self.alloc.free(self.bytes);
        }
    };

    fn state(self: *Cursor) *State {
        return @ptrCast(@alignCast(self));
    }

    pub fn begin(
        alloc: Allocator,
        program: *const Program,
        bytes: []const u8,
        expected: cut.ExpectedPoint,
        command: Input,
        limits: cut.Limits,
    ) !*Cursor {
        if (command.identity == 0) return error.InvalidCommand;
        inline for (capacities) |name| {
            if (@field(command.capacity, name) > @field(limits.capacity, name))
                return error.TooLarge;
        }
        const source = try cut.restore(alloc, program, bytes, expected, limits);
        errdefer source.deinit();
        var owner: []State = undefined;
        var copy: []u8 = undefined;
        const parts = .{ .{ &owner, 1 }, .{ &copy, bytes.len } };
        const storage = try check.context.reserve(alloc, parts);
        errdefer alloc.free(storage);
        @memcpy(copy, bytes);
        const branch = try source.trial().fork(alloc, command.answer, command.capacity);
        owner[0] = .{
            .alloc = alloc,
            .storage = storage,
            .guest = copy,
            .source = source,
            .branch = branch,
            .point = .{
                .guest = expected,
                .engine = engine(),
                .command = command,
                .steps = 0,
                .epoch = command.initial_epoch,
            },
        };
        return @ptrCast(&owner[0]);
    }

    pub fn deinit(self: *Cursor) void {
        const s = self.state();
        const source = s.source;
        s.branch.deinit();
        s.alloc.free(s.storage);
        source.deinit();
    }

    pub fn pump(self: *Cursor, fuel: *usize) !g.Dialog.Event {
        const s = self.state();
        if (s.phase != .private) return error.Finished;
        if (fuel.* == 0) return .paused;
        const room = std.math.maxInt(u64) - s.point.epoch;
        if (room == 0) return error.CounterExhausted;
        const offered: usize = @intCast(@min(fuel.*, room));
        var work = offered;
        defer {
            const used = offered - work;
            fuel.* -= used;
            s.point.steps += used;
            s.point.epoch += used;
        }
        errdefer s.phase = .failed;
        const event = try s.branch.pumpObserved(&work);
        if (event != .paused) s.phase = .boundary;
        return event;
    }

    pub fn continuation(self: *Cursor) !*g.Dialog {
        const s = self.state();
        if (s.phase != .boundary) return error.NoBoundary;
        s.phase = .borrowed;
        return s.branch;
    }

    pub fn checkpoint(self: *Cursor, alloc: Allocator, max_bytes: usize) !Snapshot {
        const s = self.state();
        if (s.phase != .private) return error.Finished;
        if (s.guest.len > max_bytes -| overhead) return error.TooLarge;
        try data.literal.checkBodySize(overhead - header + s.guest.len);
        var bytes: []u8 = undefined;
        _ = try check.context.reserve(alloc, .{.{ &bytes, overhead + s.guest.len }});
        errdefer alloc.free(bytes);
        bytes[0..16].* = wire.prefix(.engine_state, bytes.len - header);
        bytes[header..][0..head_len].* = try prefix(s.point.guest.runtime, s.guest.len);
        const tail = bytes.len - tail_len;
        @memcpy(bytes[header + head_len .. tail], s.guest);
        bytes[tail..][0..tail_len].* = try suffix(s.point);
        const digest = wire.digest(bytes[0..16], bytes[header..]);
        bytes[16..header].* = digest;
        const point = ExpectedPoint{ .endpoint = s.point, .digest = digest };
        return .{ .alloc = alloc, .bytes = bytes, .point = point };
    }

    fn load(
        alloc: Allocator,
        program: *const Program,
        bytes: []const u8,
        expected: ?ExpectedPoint,
        limits: Limits,
    ) !*Cursor {
        if (bytes.len > limits.max_bytes) return error.TooLarge;
        if (bytes.len < overhead + header) return error.Malformed;
        try data.literal.checkBodySize(bytes.len - header);
        const digest = try wire.verify(.engine_state, bytes);
        const runtime = (program.runtime() orelse return error.NoRuntime).identity;
        const body = bytes[header..];
        const guest = body[head_len .. body.len - tail_len];
        const tail = body[body.len - tail_len ..];
        const head = try prefix(runtime, guest.len);
        if (!std.mem.eql(u8, body[0..head_len], &head)) return error.IdentityMismatch;
        const cut_id = cut.ExpectedPoint{ .runtime = runtime, .cut = guest[16..header].* };
        const point = if (expected) |e| blk: {
            const p = e.endpoint;
            if (!std.mem.eql(u8, &digest, &e.digest) or !std.meta.eql(p.guest, cut_id) or
                !std.meta.eql(p.engine, engine()) or
                p.epoch != try std.math.add(u64, p.command.initial_epoch, p.steps) or
                !std.mem.eql(u8, tail, &try suffix(p))) return error.IdentityMismatch;
            break :blk p;
        } else try decode(tail, cut_id);
        if (point.steps > limits.max_steps) return error.Exhausted;
        if (limits.replay_fuel) |fuel| {
            if (point.steps > fuel.*) return error.Exhausted;
        }
        const result = try begin(alloc, program, guest, point.guest, point.command, limits.guest);
        errdefer result.deinit();
        const s = result.state();
        const run: *g.Run = @ptrCast(@alignCast(s.branch));
        try run.replayPrivate(point.steps, limits.replay_fuel);
        s.point = point;
        return result;
    }

    pub fn decodeInert(
        alloc: Allocator,
        program: *const Program,
        bytes: []const u8,
        limits: Limits,
    ) !void {
        const cursor = try load(alloc, program, bytes, null, limits);
        cursor.deinit();
    }

    pub fn restore(
        alloc: Allocator,
        program: *const Program,
        bytes: []const u8,
        expected: ExpectedPoint,
        limits: Limits,
    ) !*Cursor {
        return load(alloc, program, bytes, expected, limits);
    }
};
