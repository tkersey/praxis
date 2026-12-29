const std = @import("std");
const Program = @import("check").context.CheckedProgram;
const d = @import("praxis_data").context.calls;
const Allocator = std.mem.Allocator;
const Value = union(enum) { unit, bit: bool, byte: u8, cell: usize, function: usize };
const Closure = struct { block: usize, capture: Value };
const Frame = struct {
    block: d.Block,
    base: usize,
    installation: ?usize,
    clause: d.Slot = 0,
    attachment: u64 = 0,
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
    installations: u64 = 0,
    linear: bool = false,
    origin: ?Dialog.Occurrence = null,
    phase: union(enum) {
        running,
        waiting: Dialog.Request,
        joining: Dialog.Request,
        captured,
        copying: Copy,
        removing: Removal,
        finished: bool,
    } = .running,
    depth: usize = 0,
    functions: usize = 0,
    locations: usize = 0,

    fn checkSpace(target: d.Block, frames: usize, slots: usize) !void {
        if (frames == 0 or target.first() + target.body.len > slots) return error.NoSpace;
    }

    fn enter(
        self: *Run,
        index: usize,
        base: usize,
        closure: Closure,
        arg: Value,
        installation: ?usize,
    ) !void {
        const target = self.program.block(closure.block).?;
        try checkSpace(target, self.frames.len - index, self.values.len - base);
        self.install(index, base, target, closure.capture, arg, installation);
    }

    fn install(
        self: *Run,
        index: usize,
        base: usize,
        target: d.Block,
        capture: Value,
        arg: Value,
        installation: ?usize,
    ) void {
        self.frames[index] = .{ .block = target, .base = base, .installation = installation };
        self.values[base] = arg;
        if (target.capture != null) self.values[base + 1] = capture;
        self.depth = index + 1;
    }

    fn compute(self: *Run, slots: []const Value, op: d.Op) !Value {
        return switch (op) {
            .literal => |v| .{ .bit = v },
            .byte => |v| .{ .byte = v },
            .add_bytes => |p| .{ .byte = try std.math.add(u8, slots[p[0]].byte, slots[p[1]].byte) },
            .bit_at => |bit| .{ .bit = (slots[bit.value].byte >> bit.index) & 1 != 0 },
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
            .call, .handle, .perform, .request => unreachable,
        };
    }

    fn step(self: *Run, comptime observe: bool) !?Dialog.Event {
        const frame = &self.frames[self.depth - 1];
        const b = frame.block;
        const slots = self.values[frame.base..][0 .. b.first() + b.body.len];
        if (frame.pc < b.body.len) {
            const op = b.body[frame.pc];
            if (op == .request) {
                const request = op.request;
                self.ordinal = try std.math.add(u64, self.ordinal, 1);
                self.phase = .{ .waiting = .{
                    .occurrence = @fromBackingInt(self.generation.prefix() | self.ordinal),
                    .name = self.names[request.site],
                    .payload = slots[request.payload].bit,
                    .reply_kind = self.program.replyKind(request.site).?,
                    .nested = request.nested != null,
                } };
            } else if (op == .call) {
                const pair = op.call;
                const callee = self.closures[slots[pair[0]].function];
                try self.enter(
                    self.depth,
                    frame.base + slots.len,
                    callee,
                    slots[pair[1]],
                    frame.installation,
                );
            } else if (op == .handle) {
                const h = op.handle;
                const body = self.closures[slots[h.body].function];
                const serial = if (self.generation == .none)
                    0
                else
                    try std.math.add(u64, self.installations, 1);
                try self.enter(
                    self.depth,
                    frame.base + slots.len,
                    body,
                    slots[h.argument],
                    self.depth - 1,
                );
                frame.clause = h.clause;
                frame.attachment = serial;
                self.installations = serial;
            } else if (op == .perform) {
                const owner = self.frames[frame.installation.?];
                const clause = self.closures[self.values[owner.base + owner.clause].function];
                try self.enter(
                    self.depth,
                    frame.base + slots.len,
                    clause,
                    slots[op.perform],
                    owner.installation,
                );
                if (observe) return .{ .performed = .{
                    .attachment = @fromBackingInt(
                        self.generation.prefix() | owner.attachment,
                    ),
                    .block = clause.block,
                    .payload = slots[op.perform].bit,
                } };
            } else {
                slots[b.first() + frame.pc] = try self.compute(slots, op);
                frame.pc += 1;
            }
            return null;
        }
        return self.finishBlock(frame, slots);
    }

    fn finishBlock(self: *Run, frame: *Frame, slots: []const Value) !?Dialog.Event {
        const b = frame.block;
        const result = slots[b.result];
        if (b.branch) |edge| {
            if (slots[edge.when].bit) {
                const captured: Value = if (b.capture == null) .unit else slots[1];
                try self.enter(self.depth - 1, frame.base, .{
                    .block = edge.target,
                    .capture = captured,
                }, result, frame.installation);
                return null;
            }
        }
        if (frame.installation) |index| {
            if (index + 2 == self.depth) {
                const owner = self.frames[index];
                if (owner.block.body[owner.pc].handle.on_return) |slot| {
                    const finish = self.closures[self.values[owner.base + slot].function];
                    try self.enter(self.depth - 1, frame.base, finish, result, owner.installation);
                    return null;
                }
            }
        }
        self.depth -= 1;
        if (self.depth == 0) {
            self.phase = .{ .finished = result.bit };
            return .{ .returned = result.bit };
        }
        const caller = &self.frames[self.depth - 1];
        self.values[caller.base + caller.block.first() + caller.pc] = result;
        caller.pc += 1;
        return null;
    }

    fn create(
        alloc: Allocator,
        program: *const Program,
        entry: usize,
        bit: bool,
        dialog: ?[]const Dialog.Name,
        capacity: Capacity,
    ) !*Run {
        const bindings = dialog orelse &.{};
        if (bindings.len != program.imports()) return error.WrongBindings;
        const target = program.block(entry).?;
        try checkSpace(target, capacity.frames, capacity.values);
        const run = try reserve(alloc, program, capacity, dialog != null);
        @memcpy(run.names, bindings);
        run.install(0, 0, target, .unit, .{ .bit = bit }, null);
        return run;
    }

    fn reserve(alloc: Allocator, program: *const Program, capacity: Capacity, active: bool) !*Run {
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
            .generation = if (active) try Generation.claim() else .none,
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

    fn pump(run: *Run, fuel: *usize, comptime observe: bool) !Dialog.Event {
        if (run.phase == .captured) return error.Captured;
        if (run.phase == .finished) return error.Finished;
        while (fuel.* != 0 and run.phase != .waiting and run.phase != .joining) {
            fuel.* -= 1;
            switch (run.phase) {
                .copying => |*copy| try copy.advance(run),
                .removing => |*scan| scan.advance(run),
                .running => if (try run.step(observe)) |event| return event,
                .captured, .waiting, .joining, .finished => unreachable,
            }
        }
        return switch (run.phase) {
            .waiting, .joining => |request| .{ .request = request },
            else => .paused,
        };
    }

    const Removal = struct {
        owner: usize,
        next: usize,

        fn advance(self: *Removal, run: *Run) void {
            run.retarget(self.next, self.owner);
            self.next += 1;
            if (self.next == run.depth) run.phase = .running;
        }
    };

    fn retarget(run: *Run, index: usize, owner: usize) void {
        const frame = &run.frames[index];
        if (frame.installation == owner) frame.installation = run.frames[owner].installation;
    }

    fn shallowOwner(run: *const Run) !usize {
        const index = run.frames[run.depth - 1].installation orelse return error.NoShallow;
        const owner = run.frames[index];
        if (!owner.block.body[owner.pc].handle.allow_shallow) return error.NoShallow;
        return index;
    }

    const Copy = struct {
        const Replacement = struct { owner: usize, clause: ?d.Slot };
        from: *const Run,
        answer: Answer,
        replacement: ?Replacement,
        name: usize = 0,
        slot: usize = 0,

        fn advance(self: *Copy, to: *Run) !void {
            const from = self.from;
            if (self.name < from.names.len) {
                to.names[self.name] = from.names[self.name];
                self.name += 1;
            } else if (to.locations < from.locations) {
                to.cells[to.locations] = from.cells[to.locations];
                to.locations += 1;
            } else if (to.functions < from.functions) {
                to.closures[to.functions] = from.closures[to.functions];
                to.functions += 1;
            } else if (to.depth < from.depth) {
                const frame = from.frames[to.depth];
                if (self.slot < frame.block.first() + frame.pc) {
                    const i = frame.base + self.slot;
                    to.values[i] = from.values[i];
                    self.slot += 1;
                } else {
                    to.frames[to.depth] = frame;
                    if (self.replacement) |choice| {
                        if (choice.clause) |slot| {
                            if (choice.owner == to.depth) to.frames[to.depth].clause = slot;
                        } else to.retarget(to.depth, choice.owner);
                    }
                    to.depth += 1;
                    self.slot = 0;
                }
            } else try to.resolve(self.answer, self.selectedOwner());
        }

        fn selectedOwner(self: *const Copy) ?usize {
            const choice = self.replacement orelse return null;
            return if (choice.clause != null) choice.owner else null;
        }
    };

    fn match(self: *Run, request: Dialog.Request) !void {
        switch (self.phase) {
            .captured => return error.Captured,
            .joining => return error.ChildPending,
            .waiting => |pending| if (!std.meta.eql(pending, request)) return error.WrongRequest,
            else => return error.NotWaiting,
        }
    }

    const Answer = union(enum) { value: Value, call: struct { slot: d.Slot, input: bool } };

    fn resolve(self: *Run, answer: Answer, selected: ?usize) !void {
        const frame = &self.frames[self.depth - 1];
        switch (answer) {
            .value => |value| {
                self.values[frame.base + frame.block.first() + frame.pc] = value;
                frame.pc += 1;
            },
            .call => |call| {
                const closure = self.closures[self.values[frame.base + call.slot].function];
                const end = frame.base + frame.block.first() + frame.block.body.len;
                try self.enter(self.depth, end, closure, .{
                    .bit = call.input,
                }, selected orelse frame.installation);
            },
        }
        self.phase = .running;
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
        return @ptrCast(try Run.create(alloc, program, program.entry(), bit, null, capacity));
    }

    pub fn pump(self: *Guest, fuel: *usize) !?bool {
        return switch (try self.state().pump(fuel, false)) {
            .paused => null,
            .returned => |bit| bit,
            .request, .performed => unreachable,
        };
    }

    pub fn deinit(self: *Guest) void {
        self.state().destroy();
    }
};

pub const Dialog = opaque {
    pub const Name = [16]u8;
    const Occurrence = enum(u128) { _ };
    pub const Request = struct {
        occurrence: Occurrence,
        name: Name,
        payload: bool,
        reply_kind: d.ReplyKind = .bit,
        nested: bool = false,
    };
    pub const Progress = union(enum) { paused, request: Request, returned: bool };
    pub const Attachment = enum(u128) { _ };
    pub const Receipt = struct { attachment: Attachment, block: usize, payload: bool };
    pub const Event = union(enum) { paused, request: Request, returned: bool, performed: Receipt };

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
        return @ptrCast(try Run.create(alloc, program, program.entry(), bit, names, capacity));
    }

    pub fn startLinear(
        alloc: Allocator,
        program: *const Program,
        bit: bool,
        names: []const Name,
        capacity: Capacity,
    ) !*Dialog {
        const self = try start(alloc, program, bit, names, capacity);
        self.state().linear = true;
        return self;
    }

    pub fn deinit(self: *Dialog) void {
        self.state().destroy();
    }

    pub fn pump(self: *Dialog, fuel: *usize) !Progress {
        return switch (try self.state().pump(fuel, false)) {
            .paused => .paused,
            .returned => |bit| .{ .returned = bit },
            .request => |request| .{ .request = request },
            .performed => unreachable,
        };
    }

    pub fn pumpObserved(self: *Dialog, fuel: *usize) !Event {
        return self.state().pump(fuel, true);
    }

    pub fn beginNested(
        self: *Dialog,
        request: Request,
        alloc: Allocator,
        capacity: Capacity,
    ) !*Dialog {
        const parent = self.state();
        try parent.match(request);
        const frame = parent.frames[parent.depth - 1];
        const entry = frame.block.body[frame.pc].request.nested orelse return error.NotNested;
        parent.phase = .{ .joining = request };
        errdefer parent.phase = .{ .waiting = request };
        const child = try Run.create(
            alloc,
            parent.program,
            entry,
            request.payload,
            parent.names,
            capacity,
        );
        child.origin = request.occurrence;
        return @ptrCast(child);
    }

    pub fn join(self: *Dialog, request: Request, child: *Dialog, fuel: *usize) !bool {
        const parent = self.state();
        if (parent.phase != .joining) return error.NotWaiting;
        if (!std.meta.eql(parent.phase.joining, request)) return error.WrongRequest;
        const result = child.state();
        if (result.origin != request.occurrence) return error.WrongChild;
        if (result.phase != .finished) return error.UnfinishedChild;
        return supply(parent, .{ .value = .{ .bit = result.phase.finished } }, fuel);
    }

    pub fn reply(self: *Dialog, request: Request, answer: bool, fuel: *usize) !bool {
        return self.respond(request, .{ .value = answer }, fuel);
    }

    pub fn replyWith(self: *Dialog, request: Request, input: bool, fuel: *usize) !bool {
        return self.respond(request, .{ .compute = input }, fuel);
    }

    pub const Reply = union(enum) {
        value: bool,
        byte: u8,
        compute: bool,

        fn prepare(response: Reply, run: *const Run) !Run.Answer {
            const frame = run.frames[run.depth - 1];
            const request = frame.block.body[frame.pc].request;
            if (request.nested != null) return error.NestedRequired;
            const kind = run.program.replyKind(request.site).?;
            return switch (response) {
                .value => |bit| if (kind == .bit) .{
                    .value = .{ .bit = bit },
                } else error.WrongSort,
                .byte => |byte| if (kind == .byte) .{
                    .value = .{ .byte = byte },
                } else error.WrongSort,
                .compute => |input| .{ .call = .{
                    .slot = request.computation orelse return error.NoComputation,
                    .input = input,
                } },
            };
        }
    };

    pub fn respond(self: *Dialog, request: Request, response: Reply, fuel: *usize) !bool {
        const run = self.state();
        try run.match(request);
        return supply(run, try response.prepare(run), fuel);
    }

    pub fn replyShallow(self: *Dialog, request: Request, response: Reply, fuel: *usize) !bool {
        const run = self.state();
        try run.match(request);
        const owner = try run.shallowOwner();
        if (!try supply(run, try response.prepare(run), fuel)) return false;
        run.phase = .{ .removing = .{ .owner = owner, .next = owner + 1 } };
        return true;
    }

    fn supply(run: *Run, answer: Run.Answer, fuel: *usize) !bool {
        if (fuel.* == 0) return false;
        fuel.* -= 1;
        try run.resolve(answer, null);
        return true;
    }

    pub fn capture(self: *Dialog, request: Request) !*const Trial {
        const run = self.state();
        try run.match(request);
        const frame = run.frames[run.depth - 1];
        if (run.linear or !frame.block.body[frame.pc].request.repeatable) return error.OneShot;
        run.phase = .captured;
        return @ptrCast(run);
    }

    pub const Trial = opaque {
        pub fn fork(
            self: *const Trial,
            alloc: Allocator,
            answer: bool,
            capacity: Capacity,
        ) !*Dialog {
            return self.forkReply(alloc, .{ .value = answer }, null, capacity);
        }

        pub fn forkUnder(
            self: *const Trial,
            alloc: Allocator,
            answer: bool,
            successor: usize,
            capacity: Capacity,
        ) !*Dialog {
            return self.forkReply(alloc, .{ .value = answer }, successor, capacity);
        }

        pub fn forkShallow(
            self: *const Trial,
            alloc: Allocator,
            response: Reply,
            capacity: Capacity,
        ) !*Dialog {
            const source: *const Run = @ptrCast(@alignCast(self));
            const owner = try source.shallowOwner();
            return self.branchWith(alloc, try response.prepare(source), .{
                .owner = owner,
                .clause = null,
            }, capacity);
        }

        pub fn forkWith(
            self: *const Trial,
            alloc: Allocator,
            input: bool,
            successor: ?usize,
            capacity: Capacity,
        ) !*Dialog {
            return self.forkReply(alloc, .{ .compute = input }, successor, capacity);
        }

        pub fn forkReply(
            self: *const Trial,
            alloc: Allocator,
            response: Reply,
            successor: ?usize,
            capacity: Capacity,
        ) !*Dialog {
            const source: *const Run = @ptrCast(@alignCast(self));
            const answer = try response.prepare(source);
            return self.branchWith(alloc, answer, if (successor) |i|
                try self.select(i)
            else
                null, capacity);
        }

        fn select(self: *const Trial, successor: usize) !Run.Copy.Replacement {
            const source: *const Run = @ptrCast(@alignCast(self));
            const waiting = &source.frames[source.depth - 1];
            const request = waiting.block.body[waiting.pc].request;
            const target = switch (request.successor_target) {
                .ambient => waiting,
                .performer => blk: {
                    if (source.depth < 2) return error.NoSuccessor;
                    const caller = &source.frames[source.depth - 2];
                    if (caller.block.body[caller.pc] != .perform) return error.NoSuccessor;
                    if (caller.installation == waiting.installation) return error.NoSuccessor;
                    break :blk caller;
                },
            };
            const index = target.installation orelse return error.NoSuccessor;
            const owner = source.frames[index];
            const range = owner.block.body[owner.pc].handle.successors orelse
                return error.NoSuccessor;
            if (successor >= range.count) return error.NoSuccessor;
            return .{ .owner = index, .clause = range.first + successor };
        }

        fn branchWith(
            self: *const Trial,
            alloc: Allocator,
            answer: Run.Answer,
            replacement: ?Run.Copy.Replacement,
            capacity: Capacity,
        ) !*Dialog {
            const source: *const Run = @ptrCast(@alignCast(self));
            const frame = source.frames[source.depth - 1];
            const width = frame.base + frame.block.first() + frame.block.body.len;
            if (capacity.frames < source.depth or capacity.values < width or
                capacity.closures < source.functions or capacity.cells < source.locations)
                return error.NoSpace;
            const branch = try Run.reserve(alloc, source.program, capacity, true);
            branch.installations = source.installations;
            branch.origin = source.origin;
            branch.phase = .{
                .copying = .{ .from = source, .answer = answer, .replacement = replacement },
            };
            return @ptrCast(branch);
        }
    };
};

test "§10.3 presenting a request consumes the final generation" {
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

test "E1 only an observed dispatch spends the last generation without imports" {
    const alloc = std.testing.allocator;
    const fails = std.testing.expectError;
    const program = try Program.admit(alloc, .{
        .signatures = &.{
            .{ .input = .bit, .output = .bit },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 2 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{});
    defer program.deinit();
    const last = std.math.maxInt(usize) - 1;
    const next = Generation.next.swap(last, .monotonic);
    defer Generation.next.store(next, .monotonic);
    const claims = Generation.claims.swap(last - 1, .monotonic);
    defer Generation.claims.store(claims, .monotonic);

    var fuel: usize = 15;
    {
        const short = try Dialog.start(alloc, program, true, &.{}, .{ .frames = 2 });
        defer short.deinit();
        try fails(error.NoSpace, short.pumpObserved(&fuel));
    }
    {
        const silent = try Dialog.start(alloc, program, true, &.{}, .{});
        defer silent.deinit();
        try std.testing.expect((try silent.pump(&fuel)).returned);
    }
    {
        const seen = try Dialog.start(alloc, program, true, &.{}, .{});
        defer seen.deinit();
        const receipt = (try seen.pumpObserved(&fuel)).performed;
        try std.testing.expectEqual(last, @backingInt(receipt.attachment) >> 64);
        try std.testing.expectEqual(0, fuel);
    }
    try fails(error.CounterExhausted, Dialog.start(alloc, program, false, &.{}, .{}));
}
