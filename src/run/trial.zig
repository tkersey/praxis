//! Checkpoint encoding and cold restoration for captured guest trials.
//! Wire syntax belongs to `praxis_data.trial_cut`; semantic validation belongs
//! to `check.context.trial_cut`. This layer owns live `Run` lifetimes and the
//! single-allocation checkpoint/restore boundary.
const std = @import("std");
const data = @import("praxis_data");
const catalog = data.catalog;
const envelope = data.envelope;
const wire = data.trial_cut;
const check = @import("check");
const cut_check = check.context.trial_cut;
const Program = check.context.CheckedProgram;
const reserve = check.context.reserve;
const g = @import("guest.zig");
const Trial = g.Dialog.Trial;
const Run = g.Run;
const Allocator = std.mem.Allocator;
const IoWriter = std.Io.Writer;
const header = wire.header_size;

pub const ExpectedPoint = cut_check.ExpectedPoint;
pub const Limits = cut_check.Limits;

pub const Cut = struct {
    alloc: Allocator,
    point: ExpectedPoint,
    bytes: []const u8,

    pub fn deinit(self: Cut) void {
        self.alloc.free(self.bytes);
    }
};

pub const Restored = opaque {
    pub fn trial(self: *const Restored) *const Trial {
        return @ptrCast(self);
    }

    pub fn deinit(self: *Restored) void {
        const run: *Run = @ptrCast(@alignCast(self));
        run.destroy();
    }
};

fn u32Index(n: usize) !u32 {
    return std.math.cast(u32, n) orelse error.TooLarge;
}

const Encoder = struct {
    out: *IoWriter,
    run: *const Run,
    phase: enum { measure, roots, nodes },
    ids: []align(1) u32 = &.{},
    queue: []align(1) u32 = &.{},
    order: []align(1) u32 = &.{},
    count: usize = 0,

    fn wireWriter(self: *Encoder) wire.Writer {
        return .{ .out = self.out };
    }

    fn key(self: *const Encoder, v: g.Value) ?usize {
        return switch (v) {
            .cell => |i| i,
            .function => |i| self.run.locations + i,
            .name, .names, .record, .natural => |i| self.run.locations + self.run.functions + i,
            .unit, .bit, .byte => null,
        };
    }

    fn source(self: *const Encoder, k: usize) g.Value {
        if (k < self.run.locations) return .{ .cell = k };
        const rest = k - self.run.locations;
        if (rest < self.run.functions) return .{ .function = rest };
        const i = rest - self.run.functions;
        return switch (self.run.liveDatum(i)) {
            inline else => |_, kind| @unionInit(g.Value, @tagName(kind), i),
        };
    }

    fn children(self: *const Encoder, ref: g.Value) [2]g.Value {
        return switch (ref) {
            .name, .names, .natural => .{ .unit, .unit },
            .record => |i| blk: {
                const row = self.run.liveDatum(i).record;
                break :blk .{ row.left, row.right };
            },
            .cell => |i| .{ self.run.cells[i], .unit },
            .function => |i| .{ self.run.closures[i].capture, .unit },
            else => unreachable,
        };
    }

    fn discover(self: *Encoder, k: usize) u32 {
        if (self.ids[k] == 0) {
            self.queue[self.count] = @intCast(k);
            self.count += 1;
            self.ids[k] = @intCast(self.count);
        }
        return self.ids[k];
    }

    fn take(self: *Encoder) u32 {
        const next = @intFromPtr(self.order.ptr) - @intFromPtr(self.out.buffer.ptr);
        std.debug.assert(self.out.end <= next);
        const item = self.order[0];
        self.order = self.order[1..];
        return item;
    }

    fn records(self: *Encoder, words: []align(1) u32) !void {
        const n = self.ids.len;
        const plan = words[n..];
        var used: usize = 0;
        for (0..n) |i| {
            std.debug.assert(i < self.count);
            const k = self.queue[i];
            const available = plan.len - (n - i - 1);
            std.debug.assert(used < available);
            plan[used] = k;
            used += 1;
            for (self.children(self.source(k))) |child| {
                const id = self.key(child) orelse continue;
                std.debug.assert(used < available);
                plan[used] = self.discover(id);
                used += 1;
            }
        }
        std.debug.assert(self.count == n and n + used <= words.len);
        self.phase = .nodes;
        self.order = words[words.len - used ..];
        @memmove(self.order, plan[0..used]);
        for (0..n) |_| try self.record(self.source(self.take()));
        std.debug.assert(self.order.len == 0);
    }

    fn refId(self: *Encoder, v: g.Value) u32 {
        return switch (self.phase) {
            .measure => 0,
            .roots => self.discover(self.key(v).?),
            .nodes => self.take(),
        };
    }

    fn value(self: *Encoder, v: g.Value) !void {
        const item: wire.WireValue = switch (v) {
            .unit => .unit,
            .bit => |b| .{ .bit = b },
            .byte => |b| .{ .byte = b },
            .cell => .{ .cell = self.refId(v) },
            .function => .{ .function = self.refId(v) },
            .name => .{ .name = self.refId(v) },
            .names => .{ .names = self.refId(v) },
            .record => .{ .record = self.refId(v) },
            .natural => .{ .natural = self.refId(v) },
        };
        try self.wireWriter().value(item);
    }

    fn frame(self: *Encoder, f: g.Frame) !void {
        const op = f.block.body[f.pc];
        const dispatch: wire.Dispatch = switch (op) {
            .handle => .{ .handle = .{
                .owner = if (f.installation) |i| try u32Index(i) else null,
                .clause = @fromBackingInt(try u32Index(f.clause)),
                .attachment = f.dispatch.attachment,
            } },
            .interpret => .{ .interpret = .{
                .owner = if (f.installation) |i| try u32Index(i) else null,
                .clause = @fromBackingInt(try u32Index(f.clause)),
                .attachment = f.dispatch.attachment,
                .route = switch (f.route) {
                    .deep => .deep,
                    .bare => .bare,
                    .successor => .successor,
                },
                .converting = f.converting,
            } },
            .perform => .{ .perform = .{
                .live = f.installation == f.dispatch.owner,
                .owner = try u32Index(f.dispatch.owner),
                .entered = if (f.clause != self.run.frames[f.dispatch.owner].clause)
                    @fromBackingInt(try u32Index(f.clause))
                else
                    null,
            } },
            else => .{ .plain = .{
                .owner = if (f.installation) |i| try u32Index(i) else null,
            } },
        };
        const count = f.block.first() + f.pc;
        try self.wireWriter().frameHeader(f.code, f.pc, dispatch, count);
        for (self.run.values[f.base..][0..count]) |v| try self.value(v);
    }

    fn record(self: *Encoder, ref: g.Value) !void {
        switch (ref) {
            .natural => |i| {
                const limbs = self.run.liveDatum(i).natural;
                self.wireWriter().naturalNode(limbs) catch |err| switch (err) {
                    error.Malformed => unreachable,
                    else => |other| return other,
                };
            },
            .name => |i| try self.wireWriter().nameNode(@backingInt(self.run.liveDatum(i).name)),
            .names => |i| {
                const pair = self.run.liveDatum(i).names;
                try self.wireWriter().namesNode(@backingInt(pair.x), @backingInt(pair.y));
            },
            .record => |i| {
                const row = self.run.liveDatum(i).record;
                try self.wireWriter().recordHeader(row.product);
                try self.value(row.left);
                try self.value(row.right);
            },
            .cell => |i| {
                const v = self.run.cells[i];
                const sort: catalog.CallSort = switch (v) {
                    .bit => .cell,
                    .byte => .byte_cell,
                    .natural => .natural_cell,
                    .function => .binding,
                    else => unreachable,
                };
                try self.wireWriter().cellHeader(sort);
                try self.value(v);
            },
            .function => |i| {
                const closure = self.run.closures[i];
                const b = self.run.program.blockRef(closure.block).?;
                try self.wireWriter().closureHeader(b.signature, closure.block, b.capture != null);
                if (b.capture != null) try self.value(closure.capture);
            },
            else => unreachable,
        }
    }

    fn start(self: *Encoder, runtime: check.Identity, nodes: usize) !void {
        const run = self.run;
        const entry = run.program.entry();
        const entry_sig = run.program.blockRef(entry).?.signature;
        try self.wireWriter().prefix(
            runtime.binding,
            runtime.digest,
            entry,
            run.names,
            nodes,
            entry_sig,
            run.installations,
            run.depth,
        );
        for (run.frames[0..run.depth]) |f| try self.frame(f);
    }

    fn finish(self: *Encoder) !void {
        const run = self.run;
        const last = run.frames[run.depth - 1];
        const request = last.block.body[last.pc].request;
        try self.wireWriter().tail(request.site, run.values[last.base + request.payload].bit);
    }
};

pub fn checkpoint(self: *const Trial, alloc: Allocator, max_bytes: usize) !Cut {
    const run: *const Run = @ptrCast(@alignCast(self));
    std.debug.assert(run.phase == .captured and run.depth >= 1);
    if (run.origin != null) return error.ParentRequired;
    const runtime = (run.program.runtime() orelse return error.NoRuntime).identity;
    const count = run.locations + run.functions + run.live_records;
    if (count > std.math.maxInt(u32)) return error.TooLarge;
    var size = IoWriter.Discarding.init(&.{});
    var measure: Encoder = .{ .run = run, .out = &size.writer, .phase = .measure };
    try measure.start(runtime, count + 1);
    const start = size.fullCount();
    for (0..count) |i| try measure.record(measure.source(i));
    try measure.finish();
    try data.literal.checkBodySize(size.fullCount());
    if (size.fullCount() > max_bytes -| header) return error.TooLarge;
    const n: usize = @intCast(size.fullCount());
    var bytes: []u8 = undefined;
    _ = try reserve(alloc, .{.{ &bytes, header + n }});
    errdefer alloc.free(bytes);
    bytes[0..16].* = envelope.prefix(.guest_cut, n);
    var out = IoWriter.fixed(bytes[header..]);
    // Every serialized node occupies >= 10 + 4*edges bytes (e in 0..2) plus 29
    // trailing bytes, guaranteeing >= 26 bytes headroom between `out.end` and
    // the in-buffer tail workspace across all graph sizes and edge counts.
    const tail = out.buffer[@intCast(start)..];
    const words = std.mem.bytesAsSlice(u32, tail[0 .. tail.len - tail.len % 4]);
    std.debug.assert(words.len >= count * 2);
    var enc: Encoder = .{
        .phase = .roots,
        .out = &out,
        .run = run,
        .ids = words[0..count],
        .queue = words[words.len - count ..],
    };
    @memset(enc.ids, 0);
    try enc.start(runtime, count + 1);
    std.debug.assert(out.end == start);
    try enc.records(words);
    try enc.finish();
    std.debug.assert(out.end == n);
    const digest = envelope.digest(bytes[0..16], bytes[header..]);
    bytes[16..header].* = digest;
    return .{ .alloc = alloc, .point = .{ .runtime = runtime, .cut = digest }, .bytes = bytes };
}

pub fn decodeInert(
    alloc: Allocator,
    program: *const Program,
    bytes: []const u8,
    limits: Limits,
) !void {
    return cut_check.decodeInert(alloc, program, bytes, limits);
}

pub fn restore(
    alloc: Allocator,
    program: *const Program,
    bytes: []const u8,
    expected: ExpectedPoint,
    limits: Limits,
) !*Restored {
    const prepared = try cut_check.prepare(program, bytes, expected, limits);
    var shells: []cut_check.Shell = undefined;
    const run = try Run.reserveWith(alloc, program, prepared.exact, false, false, .{
        .{ &shells, prepared.heap_nodes },
    });
    errdefer run.destroy();
    var graph: cut_check.Graph = .{
        .program = program,
        .frames = run.frames,
        .values = run.values,
        .closures = run.closures,
        .cells = run.cells,
        .records = run.records,
        .limbs = run.limbs,
        .record_owner = run,
    };
    try cut_check.materialize(prepared, &graph, shells);
    run.depth = graph.depth;
    run.functions = graph.functions;
    run.locations = graph.locations;
    run.stored = graph.stored;
    run.used_limbs = graph.used_limbs;
    run.live_records = graph.stored;
    run.installations = graph.installations;
    run.phase = .{ .captured = null };
    const imports = prepared.parsed.imports;
    std.debug.assert(imports.len >= wire.import_name_bytes);
    const scratch = std.mem.sliceAsBytes(shells).len;
    if (scratch == 0) {
        @memcpy(std.mem.sliceAsBytes(run.names), imports);
    } else {
        const live = run.memory.len - scratch;
        const retained = run.memory[live - imports.len .. live];
        std.debug.assert(@intFromPtr(retained.ptr) >= @intFromPtr(shells.ptr));
        @memcpy(retained, imports);
        run.names = std.mem.bytesAsSlice(g.Dialog.Name, retained);
        if (alloc.resize(run.memory, live)) run.memory = run.memory[0..live];
    }
    std.debug.assert(run.phase == .captured and run.depth == prepared.exact.frames);
    return @ptrCast(run);
}
