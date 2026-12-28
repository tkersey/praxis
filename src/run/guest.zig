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

const Run = struct {
    alloc: Allocator,
    program: *const Program,
    frames: []Frame,
    values: []Value,
    closures: []Closure,
    cells: []Value,
    names: []const Dialog.Name,
    generation: usize,
    ordinal: u64 = 0,
    pending: ?Dialog.Request = null,
    depth: usize = 0,
    functions: usize = 0,
    locations: usize = 0,

    fn enter(self: *Run, index: usize, base: usize, closure: Closure, arg: Value) !void {
        const target = self.program.block(closure.block).?;
        if (index == self.frames.len or
            target.first() + target.body.len > self.values.len - base)
        {
            return error.NoSpace;
        }
        self.frames[index] = .{ .block = target, .base = base };
        self.values[base] = arg;
        if (target.capture != null) self.values[base + 1] = closure.capture;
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
                    .occurrence = @fromBackingInt(
                        (@as(u128, self.generation) << 64) | self.ordinal,
                    ),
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
        const run = try alloc.create(Run);
        errdefer alloc.destroy(run);
        const frames = try alloc.alloc(Frame, capacity.frames);
        errdefer alloc.free(frames);
        const values = try alloc.alloc(Value, capacity.values);
        errdefer alloc.free(values);
        const closures = try alloc.alloc(Closure, capacity.closures);
        errdefer alloc.free(closures);
        const names = try alloc.dupe(Dialog.Name, bindings);
        errdefer alloc.free(names);
        const cells = try alloc.alloc(Value, capacity.cells);
        errdefer alloc.free(cells);
        run.* = .{
            .alloc = alloc,
            .program = program,
            .frames = frames,
            .values = values,
            .closures = closures,
            .cells = cells,
            .names = names,
            .generation = 0,
        };
        try run.enter(0, 0, .{ .block = program.entry(), .capture = .unit }, .{ .bit = bit });
        if (names.len != 0) run.generation = try Dialog.issue();
        return run;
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
        run.alloc.free(run.cells);
        run.alloc.free(run.names);
        run.alloc.free(run.closures);
        run.alloc.free(run.values);
        run.alloc.free(run.frames);
        run.alloc.destroy(run);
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

    var next = std.atomic.Value(usize).init(1);

    fn issue() !usize {
        var id = next.load(.monotonic);
        while (id != std.math.maxInt(usize)) {
            id = next.cmpxchgWeak(id, id + 1, .monotonic, .monotonic) orelse return id;
        }
        return error.CounterExhausted;
    }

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
