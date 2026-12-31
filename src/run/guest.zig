const std = @import("std");
const check_context = @import("check").context;
const Program = check_context.CheckedProgram;
const cut_types = check_context.trial_cut;
const d = @import("praxis_data").context.calls;
const Allocator = std.mem.Allocator;
const Natural = @import("natural.zig");
pub const Value = cut_types.Value;
const Control = d.Control(Value);
pub const Datum = cut_types.Datum;
pub const Row = cut_types.Row;
pub const Closure = cut_types.Closure;
pub const Frame = cut_types.Frame;
pub const Capacity = cut_types.Capacity;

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

pub const Run = struct {
    alloc: Allocator,
    memory: []u8,
    program: *const Program,
    frames: []Frame,
    values: []Value,
    closures: []Closure,
    cells: []Value,
    forwarding: []usize,
    pending_records: []usize,
    records: []Datum,
    stored: usize = 0,
    live_records: usize = 0,
    limbs: []u32,
    used_limbs: usize = 0,
    names: []Dialog.Name,
    generation: Generation,
    ordinal: u64 = 0,
    installations: u64 = 0,
    linear: bool = false,
    origin: ?Dialog.Occurrence = null,
    phase: union(enum) {
        running,
        arithmetic: Natural,
        prepending: struct { high: []const u32, copied: usize = 0 },
        waiting: Dialog.Request,
        joining: Dialog.Request,
        capturing: Capture,
        captured: ?Dialog.Occurrence,
        copying: Copy,
        removing: Removal,
        finished: bool,
    } = .running,
    depth: usize = 0,
    functions: usize = 0,
    locations: usize = 0,

    fn checkSpace(target: *const d.Block, frames: usize, slots: usize) !void {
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
        const target = self.program.blockRef(closure.block).?;
        try checkSpace(target, self.frames.len - index, self.values.len - base);
        self.install(index, base, target, closure, arg, installation);
    }

    fn install(
        self: *Run,
        index: usize,
        base: usize,
        target: *const d.Block,
        closure: Closure,
        arg: Value,
        installation: ?usize,
    ) void {
        self.frames[index] = .{
            .code = closure.block,
            .block = target,
            .base = base,
            .installation = installation,
        };
        Control.bind(target, self.values[base..], closure.capture, arg);
        self.depth = index + 1;
    }

    fn observation(self: *const Run, v: Value) Dialog.Observation {
        return switch (v) {
            .unit => .unit,
            .bit => |b| .{ .bit = b },
            .byte => |b| .{ .byte = b },
            .natural => |i| .{ .natural = self.records[i].natural },
            .name => |i| .{ .name = self.records[i].name },
            .names => |i| .{ .names = self.records[i].names },
            .record => |i| .{ .record = @ptrCast(&self.records[i].record) },
            .cell, .function => unreachable,
        };
    }

    fn store(self: *Run, item: Datum) !Value {
        const id = self.stored;
        if (id == self.records.len) return error.NoSpace;
        self.records[id] = item;
        self.stored += 1;
        return switch (item) {
            .name => .{ .name = id },
            .names => .{ .names = id },
            .record => .{ .record = id },
            .natural => .{ .natural = id },
        };
    }

    fn project(self: *Run, v: Value, right: bool) !Value {
        if (v == .record) {
            const row = self.records[v.record].record;
            return if (right) row.right else row.left;
        }
        const pair = self.records[v.names].names;
        return self.store(.{ .name = if (right) pair.y else pair.x });
    }

    fn handle(self: *Run, f: *Frame, slots: []const Value, h: anytype) !void {
        const body = self.closures[slots[h.body].function];
        const serial = if (self.generation == .none)
            0
        else
            try std.math.add(u64, self.installations, 1);
        try self.enter(self.depth, f.base + slots.len, body, slots[h.argument], self.depth - 1);
        f.clause = h.clause;
        f.dispatch = .{ .attachment = serial };
        f.route = .deep;
        f.converting = false;
        self.installations = serial;
    }

    fn finishInterpretation(self: *Run, frame: *Frame, result: Value) !bool {
        if (self.depth < 2) return false;
        const caller = &self.frames[self.depth - 2];
        const op = caller.block.body[caller.pc];
        if (op != .interpret or caller.converting) return false;
        const slot = switch (caller.route) {
            .deep => op.interpret.on_return,
            .bare => op.interpret.on_bare,
            .successor => op.interpret.on_successor,
        };
        const finish = self.closures[self.values[caller.base + slot].function];
        try self.enter(self.depth - 1, frame.base, finish, result, caller.installation);
        caller.converting = true;
        return true;
    }

    fn number(self: *const Run, value: Value) []const u32 {
        return self.records[value.natural].natural;
    }

    fn beginNumber(self: *Run, slots: []const Value, op: d.Op) !void {
        if (self.stored == self.records.len) return error.NoSpace;
        const free = self.limbs[self.used_limbs..];
        if (op == .prepend) {
            const high = self.number(slots[op.prepend.high]);
            const low = op.prepend.low;
            if (high.len == 0 and low == 0) return self.publishNumber(&.{});
            if (free.len <= high.len) return error.NoSpace;
            free[0] = low;
            if (high.len == 0) return self.publishNumber(free[0..1]);
            self.phase = .{ .prepending = .{ .high = high } };
        } else {
            const unary = op.number().?;
            const input = self.number(slots[unary.input]);
            const action = unary.rule.change;
            const cursor = Natural.start(action, input, free) catch |err| switch (err) {
                error.InvalidNatural, error.Overlap => unreachable,
            };
            self.phase = .{ .arithmetic = cursor };
        }
    }

    fn publishNumber(self: *Run, digits: []const u32) !void {
        const value = try self.store(.{ .natural = digits });
        self.used_limbs += digits.len;
        try self.resolve(.{ .value = value }, null);
    }

    fn arithmeticStep(self: *Run) !void {
        if (self.phase == .prepending) {
            const cursor = &self.phase.prepending;
            const dest = self.limbs[self.used_limbs..];
            dest[1 + cursor.copied] = cursor.high[cursor.copied];
            cursor.copied += 1;
            if (cursor.copied == cursor.high.len)
                try self.publishNumber(dest[0 .. 1 + cursor.copied]);
        } else {
            var unit: usize = 1;
            const digits = self.phase.arithmetic.pump(&unit) catch |err| {
                self.phase = .running;
                return switch (err) {
                    error.ShortOutput => error.NoSpace,
                    error.Finished => unreachable,
                };
            };
            if (digits) |result| try self.publishNumber(result);
        }
    }

    fn compute(self: *Run, slots: []const Value, op: d.Op) !Value {
        return switch (op) {
            .copy, .read, .write, .literal, .negate, .both, .xor_bits => op.local(
                slots,
                self.cells,
            ).?,
            .zero => self.store(.{ .natural = &.{} }),
            .is_zero, .odd => blk: {
                const unary = op.number().?;
                const n = self.number(slots[unary.input]);
                const odd = n.len != 0 and n[0] & 1 == 1;
                break :blk .{ .bit = unary.testBit(n.len == 0, odd).? };
            },
            .increment, .pred0, .prepend => unreachable,
            .byte => |v| .{ .byte = v },
            .add_bytes => |p| .{ .byte = std.math.add(
                u8,
                slots[p[0]].byte,
                slots[p[1]].byte,
            ) catch return error.ByteOverflow },
            .bit_at => |bit| .{ .bit = (slots[bit.value].byte >> bit.index) & 1 != 0 },
            .fresh => |i| blk: {
                const id = self.locations;
                if (id == self.cells.len) return error.NoSpace;
                self.cells[id] = slots[i];
                self.locations += 1;
                break :blk .{ .cell = id };
            },
            .same_name => |pair| .{ .bit = self.records[slots[pair[0]].name].name ==
                self.records[slots[pair[1]].name].name },
            .pick_name => |pick| slots[if (slots[pick.condition].bit) pick.yes else pick.no],
            .pair => |pair| self.store(.{ .record = .{
                .owner = self,
                .product = pair.product,
                .left = slots[pair.left],
                .right = slots[pair.right],
            } }),
            .project => |field| self.project(slots[field.value], field.right),
            .require_true => |i| if (slots[i].bit) .unit else error.RequirementFailed,
            .close, .call, .handle, .perform, .request, .interpret, .observe => unreachable,
        };
    }

    const Mode = enum { ordinary, observed, replay };

    fn step(self: *Run, comptime mode: Mode) !?Dialog.Event {
        const observe = mode != .ordinary;
        const frame = &self.frames[self.depth - 1];
        const b = frame.block;
        const slots = self.values[frame.base..][0 .. b.first() + b.body.len];
        const op = switch (try Control.next(
            frame,
            self.depth,
            self.values,
            self.closures,
            &self.functions,
        )) {
            .closed => return null,
            .callback => unreachable,
            .enter => |jump| {
                try self.enter(jump.index, jump.base, .{
                    .block = jump.block,
                    .capture = jump.capture,
                }, jump.argument, frame.installation);
                return null;
            },
            .returned => |v| return self.finishBlock(frame, v, mode),
            .instruction => |op| op,
        };
        if (mode == .replay and (op == .request or op == .perform or op == .observe))
            return error.NotPrivate;
        if (op == .request) {
            const request = op.request;
            const id = try self.occurrence();
            self.phase = .{ .waiting = .{
                .occurrence = id,
                .name = self.names[request.site],
                .payload = slots[request.payload].bit,
                .reply_kind = self.program.replyKind(request.site).?,
                .nested = request.nested != null,
            } };
        } else if (op == .increment or op == .pred0 or op == .prepend) {
            try self.beginNumber(slots, op);
        } else if (op == .handle) {
            try self.handle(frame, slots, op.handle);
        } else if (op == .interpret) {
            try self.handle(frame, slots, op.interpret);
        } else if (op == .observe) {
            Control.put(frame, self.values, .unit);
            if (observe) return .{ .observed = self.observation(slots[op.observe]) };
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
            frame.clause = owner.clause;
            frame.dispatch = .{ .owner = frame.installation.? };
            if (observe) return .{ .performed = .{
                .attachment = @fromBackingInt(
                    self.generation.prefix() | owner.dispatch.attachment,
                ),
                .block = clause.block,
                .payload = slots[op.perform].bit,
            } };
        } else {
            Control.put(frame, self.values, try self.compute(slots, op));
        }
        return null;
    }

    fn finishBlock(
        self: *Run,
        frame: *Frame,
        result: Value,
        comptime mode: Mode,
    ) !?Dialog.Event {
        if (mode == .replay and self.depth == 1) return error.NotPrivate;
        if (try self.finishInterpretation(frame, result)) return null;
        if (frame.installation) |index| {
            if (index + 2 == self.depth) {
                const owner = self.frames[index];
                std.debug.assert(owner.block.body[owner.pc] == .handle);
                if (owner.block.body[owner.pc].handle.on_return) |slot| {
                    const finish = self.closures[self.values[owner.base + slot].function];
                    try self.enter(self.depth - 1, frame.base, finish, result, owner.installation);
                    return null;
                }
            }
        }
        if (Control.pop(self.frames, &self.depth, self.values, result)) |value| {
            self.phase = .{ .finished = value.bit };
            return .{ .returned = value.bit };
        }
        return null;
    }

    const Start = union(enum) {
        silent,
        dialog: []const Dialog.Name,
        linear: []const Dialog.Name,
    };

    pub fn create(
        alloc: Allocator,
        program: *const Program,
        entry: usize,
        input: anytype,
        start: Start,
        capacity: Capacity,
        scratch: anytype,
    ) !*Run {
        const target = program.blockRef(entry).?;
        const sort = program.signature(target.signature).?.input;
        if (@TypeOf(input) == bool) {
            if (sort != .bit) return error.WrongSort;
        } else if (sort != .names) return error.WrongSort;
        const bindings = switch (start) {
            .silent => &.{},
            .dialog, .linear => |names| names,
        };
        if (bindings.len != program.imports()) return error.WrongBindings;
        if (@TypeOf(input) != bool and capacity.records == 0) return error.NoSpace;
        try checkSpace(target, capacity.frames, capacity.values);
        const run = try reserve(alloc, program, capacity, start, scratch);
        @memcpy(run.names, bindings);
        const arg: Value = if (@TypeOf(input) == bool) .{ .bit = input } else blk: {
            run.records[0] = .{ .names = input };
            run.stored = 1;
            break :blk .{ .names = 0 };
        };
        const root: Closure = .{ .block = entry, .capture = .unit };
        run.install(0, 0, target, root, arg, null);
        return run;
    }

    fn reserve(
        alloc: Allocator,
        program: *const Program,
        capacity: Capacity,
        mode: std.meta.Tag(Start),
        scratch: anytype,
    ) !*Run {
        var cap = capacity;
        if (!program.usesRecords()) {
            cap.records = 0;
            cap.limbs = 0;
        }
        const run = try reserveWith(alloc, program, cap, mode != .silent, mode == .dialog, scratch);
        run.linear = mode == .linear;
        return run;
    }

    pub fn reserveWith(
        alloc: Allocator,
        program: *const Program,
        capacity: Capacity,
        active: bool,
        needs_forwarding: bool,
        scratch: anytype,
    ) !*Run {
        var owner: []Run = undefined;
        var words: []usize = undefined;
        const per_word = @sizeOf(usize) / @sizeOf(u32);
        const count = capacity.limbs / per_word + @intFromBool(capacity.limbs % per_word != 0);
        var run: Run = .{
            .alloc = alloc,
            .memory = undefined,
            .program = program,
            .frames = undefined,
            .values = undefined,
            .closures = undefined,
            .cells = undefined,
            .forwarding = undefined,
            .pending_records = undefined,
            .records = undefined,
            .limbs = undefined,
            .names = undefined,
            .generation = if (active) try Generation.claim() else .none,
        };
        errdefer run.generation.release();
        const trace = needs_forwarding and program.imports() != 0;
        const nodes = if (!trace) 0 else blk: {
            const sum = std.math.add(usize, capacity.cells, capacity.closures) catch
                return error.OutOfMemory;
            break :blk std.math.add(usize, sum, capacity.records) catch return error.OutOfMemory;
        };
        run.memory = try check_context.reserve(alloc, .{
            .{ &owner, 1 },
            .{ &run.records, capacity.records },
            .{ &run.frames, capacity.frames },
            .{ &run.values, capacity.values },
            .{ &run.closures, capacity.closures },
            .{ &run.cells, capacity.cells },
            .{ &run.forwarding, nodes },
            .{ &run.pending_records, if (trace) capacity.records else 0 },
            .{ &words, count },
        } ++ scratch ++ .{
            .{ &run.names, program.imports() },
        });
        run.limbs = std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(words))[0..capacity.limbs];
        owner[0] = run;
        return &owner[0];
    }

    fn pump(run: *Run, fuel: *usize, comptime mode: Mode) !Dialog.Event {
        return run.advanceMode(fuel, mode) catch |err| switch (err) {
            error.ByteOverflow => error.Overflow,
            else => |other| other,
        };
    }

    pub fn advance(run: *Run, fuel: *usize, comptime observe: bool) !Dialog.Event {
        return run.advanceMode(fuel, if (observe) .observed else .ordinary);
    }

    pub fn replayPrivate(run: *Run, count: u64, fuel: ?*usize) !void {
        if (fuel) |shared| {
            if (count > shared.*) return error.Exhausted;
        }
        var left = count;
        while (left != 0) {
            const offered: usize = @intCast(@min(left, std.math.maxInt(usize)));
            var available = offered;
            defer if (fuel) |shared| {
                shared.* -= offered - available;
            };
            left -= offered;
            if (try run.pump(&available, .replay) != .paused or available != 0)
                return error.NotPrivate;
        }
    }

    fn advanceMode(run: *Run, fuel: *usize, comptime mode: Mode) !Dialog.Event {
        if (run.phase == .captured or run.phase == .capturing) return error.Captured;
        if (run.phase == .finished) return error.Finished;
        while (fuel.* != 0 and run.phase != .waiting and run.phase != .joining) {
            fuel.* -= 1;
            switch (run.phase) {
                .copying => |*copy| try copy.advance(run),
                .arithmetic, .prepending => try run.arithmeticStep(),
                .removing => |*scan| scan.advance(run),
                .running => if (try run.step(mode)) |event| return event,
                .capturing, .captured, .waiting, .joining, .finished => unreachable,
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
        if (frame.installation == owner) {
            if (index == owner + 1) {
                const handler = &run.frames[owner];
                handler.route = .bare;
                const op = handler.block.body[handler.pc];
                if (op == .interpret) handler.clause = op.interpret.clause;
            }
            frame.installation = run.frames[owner].installation;
        }
    }

    fn shallowOwner(run: *const Run) !usize {
        const index = run.frames[run.depth - 1].installation orelse return error.NoShallow;
        const owner = run.frames[index];
        const op = owner.block.body[owner.pc];
        if (op != .interpret and !op.handle.allow_shallow) return error.NoShallow;
        return index;
    }

    pub fn liveDatum(self: *const Run, id: usize) Datum {
        std.debug.assert(id < self.live_records);
        if (self.pending_records.len == 0) return self.records[id];
        const raw = self.records[self.pending_records[id]];
        return switch (raw) {
            .name, .names, .natural => raw,
            .record => |row| .{ .record = .{
                .owner = row.owner,
                .product = row.product,
                .left = self.remapRecord(row.left),
                .right = self.remapRecord(row.right),
            } },
        };
    }

    fn remapRecord(self: *const Run, v: Value) Value {
        return switch (v) {
            inline .name, .names, .record, .natural => |old, kind| @unionInit(
                Value,
                @tagName(kind),
                self.forwarding[old] - 1,
            ),
            else => v,
        };
    }

    const Capture = struct {
        request: Dialog.Request,
        stage: enum { clear, trace, cells, functions } = .clear,
        cursor: usize = 0,
        frame: usize = 0,
        next: ?*Value = null,
        cells: usize = 0,
        functions: usize = 0,
        records: usize = 0,
        limbs: usize = 0,
        pending: usize = 0,
        pending_right: bool = false,

        fn discoverRecord(self: *Capture, run: *Run, v: Value) ?usize {
            const id = switch (v) {
                .name, .names, .record, .natural => |index| index,
                else => return null,
            };
            const dest = &run.forwarding[id];
            if (dest.* == 0) {
                run.pending_records[self.records] = id;
                self.records += 1;
                dest.* = self.records;
                if (v == .natural) self.limbs += run.records[id].natural.len;
            }
            return dest.* - 1;
        }

        fn visit(self: *Capture, run: *Run, value: *Value) void {
            self.next = null;
            switch (value.*) {
                inline .cell, .function => |id, kind| {
                    const cell = kind == .cell;
                    const offset = run.stored + if (cell) id else run.locations + id;
                    const dest = &run.forwarding[offset];
                    if (dest.* == 0) {
                        const count = if (cell) &self.cells else &self.functions;
                        count.* += 1;
                        dest.* = count.*;
                        self.next = if (cell) &run.cells[id] else &run.closures[id].capture;
                    }
                    value.* = @unionInit(Value, @tagName(kind), dest.* - 1);
                },
                inline .name, .names, .record, .natural => |_, kind| {
                    const id = self.discoverRecord(run, value.*).?;
                    value.* = @unionInit(Value, @tagName(kind), id);
                },
                .unit, .bit, .byte => {},
            }
        }

        fn relocate(self: *Capture, items: anytype, map: []usize) bool {
            const i = self.cursor;
            if (i == items.len) return true;
            if (map[i] != 0) {
                const dest = map[i] - 1;
                if (dest != i) {
                    std.mem.swap(@TypeOf(items[i]), &items[i], &items[dest]);
                    map[i] = map[dest];
                }
                map[dest] = 0;
            } else self.cursor += 1;
            return self.cursor == items.len;
        }

        fn traceRecordChild(self: *Capture, run: *Run) void {
            const item = run.records[run.pending_records[self.pending]];
            if (item != .record) {
                self.pending += 1;
                return;
            }
            if (!self.pending_right) {
                self.pending_right = true;
                _ = self.discoverRecord(run, item.record.left);
                return;
            }
            self.pending_right = false;
            self.pending += 1;
            _ = self.discoverRecord(run, item.record.right);
        }

        fn advance(self: *Capture, run: *Run) void {
            switch (self.stage) {
                .clear => {
                    if (self.cursor < run.stored + run.locations + run.functions) {
                        run.forwarding[self.cursor] = 0;
                        self.cursor += 1;
                        return;
                    }
                    self.cursor = 0;
                    self.stage = .trace;
                },
                .trace => {
                    if (self.next) |edge| return self.visit(run, edge);
                    if (self.pending < self.records) return self.traceRecordChild(run);
                    const frame = run.frames[self.frame];
                    if (self.cursor < frame.block.first() + frame.pc) {
                        const root = &run.values[frame.base + self.cursor];
                        self.cursor += 1;
                        return self.visit(run, root);
                    }
                    self.cursor = 0;
                    self.frame += 1;
                    if (self.frame == run.depth) self.stage = .cells;
                },
                .cells => {
                    const map = run.forwarding[run.stored..];
                    if (!self.relocate(run.cells[0..run.locations], map)) return;
                    self.cursor = 0;
                    self.stage = .functions;
                },
                .functions => {
                    const map = run.forwarding[run.stored + run.locations ..];
                    if (!self.relocate(run.closures[0..run.functions], map)) return;
                    run.live_records = self.records;
                    run.used_limbs = self.limbs;
                    run.locations = self.cells;
                    run.functions = self.functions;
                    const subject = self.request.occurrence;
                    run.phase = .{ .captured = subject };
                },
            }
        }
    };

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
            } else if (to.stored < from.live_records) {
                var item = from.liveDatum(to.stored);
                if (item == .record) item.record.owner = to;
                if (item == .natural) {
                    const digits = item.natural;
                    const out = to.limbs[to.used_limbs..][0..digits.len];
                    if (self.slot < digits.len) {
                        out[self.slot] = digits[self.slot];
                        self.slot += 1;
                        return;
                    }
                    item.natural = out;
                    to.used_limbs += out.len;
                    self.slot = 0;
                }
                to.records[to.stored] = item;
                to.stored += 1;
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
                            if (choice.owner == to.depth) {
                                to.frames[to.depth].clause = slot;
                                to.frames[to.depth].route = .successor;
                            }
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

    fn occurrence(self: *Run) !Dialog.Occurrence {
        self.ordinal = try std.math.add(u64, self.ordinal, 1);
        return @fromBackingInt(self.generation.prefix() | self.ordinal);
    }

    pub fn rebind(self: *Run) !void {
        if (self.phase == .waiting) self.phase.waiting.occurrence = try self.occurrence();
    }

    pub fn cleanup(self: *Run, block: usize, resource: u8, tag: u8, code: u8) void {
        const target = self.program.blockRef(block).?;
        const sort = self.program.signature(target.signature).?.input;
        self.records[0] = .{ .record = .{
            .owner = self,
            .product = sort.record,
            .left = .{ .byte = tag },
            .right = .{ .byte = code },
        } };
        self.stored = 1;
        self.used_limbs = 0;
        self.functions = 0;
        self.locations = 0;
        self.phase = .running;
        self.install(0, 0, target, .{
            .block = block,
            .capture = .{ .byte = resource },
        }, .{ .record = 0 }, null);
    }

    fn match(self: *Run, request: Dialog.Request) !void {
        switch (self.phase) {
            .capturing, .captured => return error.Captured,
            .joining => return error.ChildPending,
            .waiting => |pending| if (!std.meta.eql(pending, request)) return error.WrongRequest,
            else => return error.NotWaiting,
        }
    }

    const Answer = union(enum) {
        value: Value,
        names: Dialog.Names,
        call: struct { slot: d.Slot, input: bool },
    };

    fn resolve(self: *Run, answer: Answer, selected: ?usize) !void {
        const frame = &self.frames[self.depth - 1];
        switch (answer) {
            .names => |pair| Control.put(frame, self.values, try self.store(.{ .names = pair })),
            .value => |value| Control.put(frame, self.values, value),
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

    pub fn destroy(run: *Run) void {
        run.generation.release();
        run.alloc.free(run.memory);
    }
};

pub const Guest = opaque {
    fn state(self: *Guest) *Run {
        return @ptrCast(@alignCast(self));
    }

    pub fn start(alloc: Allocator, program: *const Program, bit: bool, capacity: Capacity) !*Guest {
        const entry = program.entry();
        return @ptrCast(try Run.create(alloc, program, entry, bit, .silent, capacity, .{}));
    }

    pub fn pump(self: *Guest, fuel: *usize) !?bool {
        return switch (try self.state().pump(fuel, .ordinary)) {
            .paused => null,
            .returned => |bit| bit,
            .request, .performed, .observed => unreachable,
        };
    }

    pub fn deinit(self: *Guest) void {
        self.state().destroy();
    }
};

pub const Dialog = opaque {
    pub const Name = [16]u8;
    pub const Occurrence = enum(u128) { _ };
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
    pub const Event = union(enum) {
        paused,
        request: Request,
        returned: bool,
        performed: Receipt,
        observed: Observation,
    };

    pub const Atom = cut_types.Atom;
    pub const Names = cut_types.Names;
    pub const Observation = union(enum) {
        unit,
        bit: bool,
        byte: u8,
        natural: []const u32,
        name: Atom,
        names: Names,
        record: *const Record,
    };
    pub const Record = opaque {
        fn row(self: *const Record) *const Row {
            return @ptrCast(@alignCast(self));
        }

        fn owner(self: *const Record) *const Run {
            return @ptrCast(@alignCast(self.row().owner.?));
        }

        pub fn product(self: *const Record) usize {
            return self.row().product;
        }

        pub fn left(self: *const Record) Observation {
            return self.owner().observation(self.row().left);
        }

        pub fn right(self: *const Record) Observation {
            return self.owner().observation(self.row().right);
        }
    };

    pub fn startNames(
        alloc: Allocator,
        program: *const Program,
        input: Names,
        bindings: []const Name,
        capacity: Capacity,
    ) !*Dialog {
        const mode = Run.Start{ .dialog = bindings };
        const entry = program.entry();
        return @ptrCast(try Run.create(alloc, program, entry, input, mode, capacity, .{}));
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
        const mode = Run.Start{ .dialog = names };
        return @ptrCast(try Run.create(alloc, program, program.entry(), bit, mode, capacity, .{}));
    }

    pub fn startLinear(
        alloc: Allocator,
        program: *const Program,
        bit: bool,
        names: []const Name,
        capacity: Capacity,
    ) !*Dialog {
        const mode = Run.Start{ .linear = names };
        return @ptrCast(try Run.create(alloc, program, program.entry(), bit, mode, capacity, .{}));
    }

    pub fn deinit(self: *Dialog) void {
        self.state().destroy();
    }

    pub fn pump(self: *Dialog, fuel: *usize) !Progress {
        return switch (try self.state().pump(fuel, .ordinary)) {
            .paused => .paused,
            .returned => |bit| .{ .returned = bit },
            .request => |request| .{ .request = request },
            .performed, .observed => unreachable,
        };
    }

    pub const Terminal = struct {
        program: @import("check").Identity,
        answer: bool,

        pub fn bytes(self: Terminal) [65]u8 {
            return self.program.binding ++ self.program.digest ++ [1]u8{@intFromBool(self.answer)};
        }
    };

    pub fn terminal(self: *const Dialog) !Terminal {
        const active: *const Run = @ptrCast(@alignCast(self));
        if (active.origin != null) return error.ParentRequired;
        if (active.phase != .finished) return error.Unfinished;
        const image = active.program.runtime() orelse return error.NoRuntime;
        return .{ .program = image.identity, .answer = active.phase.finished };
    }

    pub fn pumpObserved(self: *Dialog, fuel: *usize) !Event {
        return self.state().pump(fuel, .observed);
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
            .{ .dialog = parent.names },
            capacity,
            .{},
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
        names: Names,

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
                .names => |pair| if (kind == .names) .{ .names = pair } else error.WrongSort,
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

    pub fn captureStep(self: *Dialog, request: Request, fuel: *usize) !?*const Trial {
        const run = self.state();
        if (run.phase == .capturing) {
            if (!std.meta.eql(run.phase.capturing.request, request)) return error.WrongRequest;
        } else {
            try run.match(request);
            const frame = run.frames[run.depth - 1];
            if (run.linear or !frame.block.body[frame.pc].request.repeatable) return error.OneShot;
            std.debug.assert(run.forwarding.len >= run.stored + run.locations + run.functions);
            std.debug.assert(run.pending_records.len >= run.stored);
            if (fuel.* == 0) return null;
            run.phase = .{ .capturing = .{ .request = request } };
        }
        while (fuel.* != 0) {
            fuel.* -= 1;
            run.phase.capturing.advance(run);
            if (run.phase == .captured) return @ptrCast(run);
        }
        return null;
    }

    pub fn capture(self: *Dialog, request: Request) !*const Trial {
        var fuel: usize = std.math.maxInt(usize);
        return (try self.captureStep(request, &fuel)).?;
    }

    pub const Trial = opaque {
        const cut = @import("trial.zig");
        pub const ExpectedPoint = cut.ExpectedPoint;
        pub const Cut = cut.Cut;
        pub const Restored = cut.Restored;
        pub const Limits = cut.Limits;
        pub const checkpoint = cut.checkpoint;
        pub const decodeInert = cut.decodeInert;
        pub const restore = cut.restore;
        pub const ReturnPath = @import("returns.zig").Path;
        pub const returnPath = @import("returns.zig").inspect;
        pub fn subject(self: *const Trial) ?Occurrence {
            const source: *const Run = @ptrCast(@alignCast(self));
            return source.phase.captured;
        }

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
            const op = owner.block.body[owner.pc];
            if (op == .interpret) {
                if (successor != 0) return error.NoSuccessor;
                return .{ .owner = index, .clause = op.interpret.successor };
            }
            const range = op.handle.successors orelse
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
            const extra: usize = @intFromBool(answer == .names);
            if (capacity.records < source.live_records or
                capacity.records - source.live_records < extra)
                return error.NoSpace;
            if (capacity.limbs < source.used_limbs) return error.NoSpace;
            if (capacity.frames < source.depth or capacity.values < width or
                capacity.closures < source.functions or capacity.cells < source.locations)
                return error.NoSpace;
            const branch = try Run.reserve(alloc, source.program, capacity, .dialog, .{});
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

test "§6.2 exhausting request ordinals never exposes an unissued reply slot" {
    const alloc = std.testing.allocator;
    const fails = std.testing.expectError;
    const equal = std.testing.expectEqual;
    const program = try Program.admit(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{
            .signature = 0,
            .body = &.{.{ .request = .{ .site = 0, .payload = 0 } }},
            .result = 0,
            .branch = .{ .when = 1, .target = 0 },
        }},
    }, .{});
    defer program.deinit();
    const last: u64 = std.math.maxInt(u64);
    const names = [_]Dialog.Name{@splat('R')};
    for (1..5) |count| {
        const dialog = try Dialog.start(alloc, program, true, &names, .{});
        defer dialog.deinit();
        const run = dialog.state();
        run.ordinal = last - count;
        var fuel: usize = 3 * count + 2;
        var prior: ?Dialog.Request = null;
        for (0..count) |i| {
            const q = (try dialog.pump(&fuel)).request;
            const ordinal: u64 = @truncate(@backingInt(q.occurrence));
            try equal(last - count + i + 1, ordinal);
            try std.testing.expect(try dialog.reply(q, true, &fuel));
            prior = q;
        }
        try fails(error.Overflow, dialog.pump(&fuel));
        try equal(1, fuel);
        var none: usize = 0;
        try std.testing.expect(try dialog.pump(&none) == .paused);
        if (prior) |q| try fails(error.NotWaiting, dialog.reply(q, false, &fuel));
        try fails(error.Overflow, dialog.pump(&fuel));
        try equal(0, fuel);
        try std.testing.expect(try dialog.pump(&fuel) == .paused);
    }
}

test "§10.2 private replay stops before dispatch, observation, request or return" {
    const alloc = std.testing.allocator;
    const fails = std.testing.expectError;
    const expect = std.testing.expect;
    const program = try Program.admit(alloc, .{
        .operations = 1,
        .products = &.{.{ .left = .bit, .right = .bit }},
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 2 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
                .{ .pair = .{ .product = 0, .left = 0, .right = 3 } },
                .{ .observe = 4 },
                .{ .request = .{ .site = 0, .payload = 0 } },
            }, .result = 6 },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{});
    defer program.deinit();
    const names = [_]Dialog.Name{@splat('P')};
    const dialog = try Dialog.start(alloc, program, true, &names, .{});
    defer dialog.deinit();
    const run = dialog.state();
    var fuel: usize = 5;
    try fails(error.NotPrivate, run.replayPrivate(4, null));
    try expect(run.depth == 2 and run.generation == .reserved);
    try expect((try dialog.pumpObserved(&fuel)) == .performed);
    try fails(error.NotPrivate, run.replayPrivate(4, null));
    try expect(run.depth == 1 and run.frames[0].pc == 4);
    try expect((try dialog.pumpObserved(&fuel)) == .observed);
    try fails(error.NotPrivate, run.replayPrivate(1, null));
    try expect(run.ordinal == 0 and run.phase == .running);
    const request = (try dialog.pumpObserved(&fuel)).request;
    try expect(try dialog.reply(request, true, &fuel));
    try fails(error.NotPrivate, run.replayPrivate(1, null));
    try expect(run.depth == 1 and run.phase == .running);
    try expect((try dialog.pumpObserved(&fuel)).returned);
    try expect(fuel == 0);
}
