const std = @import("std");
const Program = @import("check").context.CheckedProgram;
const d = @import("praxis_data").context.calls;
const Allocator = std.mem.Allocator;
const Value = union(enum) { unit, bit: bool, cell: usize, function: usize };
const Closure = struct { block: usize, capture: Value };
const Frame = struct {
    block: d.Block,
    base: usize,
    pc: usize = 0,
};

pub const Capacity = struct {
    frames: usize = 64,
    values: usize = 1024,
    closures: usize = 256,
    cells: usize = 64,
};

const Generation = enum(usize) {
    none = 0,
    reserved = std.math.maxInt(usize),
    _,

    var next = std.atomic.Value(usize).init(1);
    var claims = std.atomic.Value(usize).init(0);

    fn claim() !Generation {
        var count = claims.load(.monotonic);
        while (count != std.math.maxInt(usize) - 1) {
            count = claims.cmpxchgWeak(count, count + 1, .monotonic, .monotonic) orelse
                return .reserved;
        }
        return error.CounterExhausted;
    }

    fn prefix(self: *Generation) u128 {
        std.debug.assert(self.* != .none);
        if (self.* == .reserved) self.* = @fromBackingInt(next.fetchAdd(1, .monotonic));
        return @as(u128, @backingInt(self.*)) << 64;
    }

    fn release(self: Generation) void {
        if (self == .reserved) _ = claims.fetchSub(1, .monotonic);
    }
};

const Run = struct {
    alloc: Allocator,
    memory: []u8,
    program: *const Program,
    frames: []Frame,
    values: []Value,
    closures: []Closure,
    cells: []Value,
    names: []Dialog.Name,
    generation: Generation,
    ordinal: u64 = 0,
    pending: ?Dialog.Request = null,
    depth: usize = 0,
    functions: usize = 0,
    locations: usize = 0,

    fn checkSpace(target: d.Block, frames: usize, slots: usize) !void {
        if (frames == 0 or target.first() + target.body.len > slots) return error.NoSpace;
    }

    fn enter(self: *Run, index: usize, base: usize, closure: Closure, arg: Value) !void {
        const target = self.program.block(closure.block).?;
        try checkSpace(target, self.frames.len - index, self.values.len - base);
        self.install(index, base, target, closure.capture, arg);
    }

    fn install(
        self: *Run,
        index: usize,
        base: usize,
        target: d.Block,
        capture: Value,
        arg: Value,
    ) void {
        self.frames[index] = .{ .block = target, .base = base };
        self.values[base] = arg;
        if (target.capture != null) self.values[base + 1] = capture;
        self.depth = index + 1;
    }

    fn compute(self: *Run, slots: []const Value, op: d.Op) !Value {
        return switch (op) {
            .literal => |v| .{ .bit = v },
            .copy => |i| slots[i],
            .negate => |i| .{ .bit = !slots[i].bit },
            .both => |p| .{ .bit = slots[p[0]].bit and slots[p[1]].bit },
            .xor_bits => |p| .{ .bit = slots[p[0]].bit != slots[p[1]].bit },
            .fresh => |i| blk: {
                const id = self.locations;
                if (id == self.cells.len) return error.NoSpace;
                self.cells[id] = slots[i];
                self.locations += 1;
                break :blk .{ .cell = id };
            },
            .read => |i| self.cells[slots[i].cell],
            .write => |p| blk: {
                self.cells[slots[p[0]].cell] = slots[p[1]];
                break :blk .unit;
            },
            .close => |c| blk: {
                const id = self.functions;
                if (id == self.closures.len) return error.NoSpace;
                self.closures[id] = .{
                    .block = c.block,
                    .capture = if (c.capture) |i| slots[i] else .unit,
                };
                self.functions += 1;
                break :blk .{ .function = id };
            },
            .call, .request => unreachable,
        };
    }

    fn step(self: *Run) !?bool {
        const frame = &self.frames[self.depth - 1];
        const b = frame.block;
        const slots = self.values[frame.base..][0 .. b.first() + b.body.len];
        if (frame.pc < b.body.len) {
            const op = b.body[frame.pc];
            if (op == .request) {
                const request = op.request;
                self.ordinal = try std.math.add(u64, self.ordinal, 1);
                self.pending = .{
                    .occurrence = @fromBackingInt(self.generation.prefix() | self.ordinal),
                    .name = self.names[request.site],
                    .payload = slots[request.payload].bit,
                };
            } else if (op == .call) {
                const pair = op.call;
                const callee = self.closures[slots[pair[0]].function];
                try self.enter(self.depth, frame.base + slots.len, callee, slots[pair[1]]);
            } else {
                slots[b.first() + frame.pc] = try self.compute(slots, op);
                frame.pc += 1;
            }
            return null;
        }
        return self.finishBlock(frame, slots);
    }

    fn finishBlock(self: *Run, frame: *Frame, slots: []const Value) !?bool {
        const b = frame.block;
        const result = slots[b.result];
        if (b.branch) |edge| {
            if (slots[edge.when].bit) {
                const captured: Value = if (b.capture == null) .unit else slots[1];
                try self.enter(self.depth - 1, frame.base, .{
                    .block = edge.target,
                    .capture = captured,
                }, result);
                return null;
            }
        }
        self.depth -= 1;
        if (self.depth == 0) return result.bit;
        const caller = &self.frames[self.depth - 1];
        self.values[caller.base + caller.block.first() + caller.pc] = result;
        caller.pc += 1;
        return null;
    }

    fn create(
        alloc: Allocator,
        program: *const Program,
        bit: bool,
        bindings: []const Dialog.Name,
        capacity: Capacity,
    ) !*Run {
        if (bindings.len != program.imports()) return error.WrongBindings;
        const entry = program.block(program.entry()).?;
        try checkSpace(entry, capacity.frames, capacity.values);
        const run = try reserve(alloc, program, capacity, bindings.len != 0);
        @memcpy(run.names, bindings);
        run.install(0, 0, entry, .unit, .{ .bit = bit });
        return run;
    }

    fn reserve(alloc: Allocator, program: *const Program, capacity: Capacity, dialog: bool) !*Run {
        var owner: []Run = undefined;
        var run: Run = .{
            .alloc = alloc,
            .memory = undefined,
            .program = program,
            .frames = undefined,
            .values = undefined,
            .closures = undefined,
            .cells = undefined,
            .names = undefined,
            .generation = if (dialog) try Generation.claim() else .none,
        };
        errdefer run.generation.release();
        run.memory = try @import("check").context.reserve(alloc, .{
            .{ &owner, 1 },
            .{ &run.frames, capacity.frames },
            .{ &run.values, capacity.values },
            .{ &run.closures, capacity.closures },
            .{ &run.cells, capacity.cells },
            .{ &run.names, program.imports() },
        });
        owner[0] = run;
        return &owner[0];
    }

    fn pump(run: *Run, fuel: *usize) !?bool {
        if (run.depth == 0) return error.Finished;
        while (fuel.* != 0 and run.pending == null) {
            fuel.* -= 1;
            if (try run.step()) |answer| return answer;
        }
        return null;
    }

    fn destroy(run: *Run) void {
        run.generation.release();
        run.alloc.free(run.memory);
    }
};

pub const Guest = opaque {
    fn state(self: *Guest) *Run {
        return @ptrCast(@alignCast(self));
    }

    pub fn start(alloc: Allocator, program: *const Program, bit: bool, capacity: Capacity) !*Guest {
        return @ptrCast(try Run.create(alloc, program, bit, &.{}, capacity));
    }

    pub fn pump(self: *Guest, fuel: *usize) !?bool {
        return self.state().pump(fuel);
    }

    pub fn deinit(self: *Guest) void {
        self.state().destroy();
    }
};

pub const Dialog = opaque {
    pub const Name = [16]u8;
    pub const Request = struct { occurrence: enum(u128) { _ }, name: Name, payload: bool };
    pub const Progress = union(enum) { paused, request: Request, returned: bool };

    fn state(self: *Dialog) *Run {
        return @ptrCast(@alignCast(self));
    }

    pub fn start(
        alloc: Allocator,
        program: *const Program,
        bit: bool,
        names: []const Name,
        capacity: Capacity,
    ) !*Dialog {
        return @ptrCast(try Run.create(alloc, program, bit, names, capacity));
    }

    pub fn deinit(self: *Dialog) void {
        self.state().destroy();
    }

    pub fn pump(self: *Dialog, fuel: *usize) !Progress {
        const run = self.state();
        if (try run.pump(fuel)) |answer| return .{ .returned = answer };
        return if (run.pending) |r| .{ .request = r } else .paused;
    }

    pub fn reply(self: *Dialog, request: Request, answer: bool, fuel: *usize) !bool {
        const run = self.state();
        const pending = run.pending orelse return error.NotWaiting;
        if (!std.meta.eql(pending, request)) return error.WrongRequest;
        if (fuel.* == 0) return false;
        fuel.* -= 1;
        const frame = &run.frames[run.depth - 1];
        run.values[frame.base + frame.block.first() + frame.pc] = .{ .bit = answer };
        frame.pc += 1;
        run.pending = null;
        return true;
    }
};

test "§10.3 only presenting a request consumes the final generation" {
    const alloc = std.testing.allocator;
    const fails = std.testing.expectError;
    const names = [_]Dialog.Name{@splat(0x62)};
    const program = try Program.admit(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{ .signature = 0, .body = &.{
            .{ .fresh = 0 }, .{ .request = .{ .site = 0, .payload = 0 } },
        }, .result = 2 }},
    }, .{});
    defer program.deinit();

    const last = std.math.maxInt(usize) - 1;
    const next = Generation.next.swap(last, .monotonic);
    defer Generation.next.store(next, .monotonic);
    const claims = Generation.claims.swap(last - 1, .monotonic);
    defer Generation.claims.store(claims, .monotonic);
    var cap: Capacity = .{ .frames = 1, .values = 3, .cells = 0, .closures = 0 };
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try fails(error.OutOfMemory, Dialog.start(empty.allocator(), program, true, &names, cap));
    var fuel: usize = 4;
    {
        const run = try Dialog.start(alloc, program, true, &names, cap);
        defer run.deinit();
        try fails(error.CounterExhausted, Dialog.start(alloc, program, false, &names, cap));
        try fails(error.NoSpace, run.pump(&fuel));
    }
    cap.cells = 1;
    {
        const retry = try Dialog.start(alloc, program, true, &names, cap);
        defer retry.deinit();
        const request = (try retry.pump(&fuel)).request;
        try std.testing.expectEqual(last, @backingInt(request.occurrence) >> 64);
    }
    try fails(error.CounterExhausted, Dialog.start(alloc, program, false, &names, cap));
}
