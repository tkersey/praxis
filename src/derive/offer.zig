const data = @import("praxis_data");
const d = data.context.calls;
const law = @import("law").context;
const Limits = data.DerivationLimits;

pub const Offer = enum { up, visit, down };

const Origin = enum(u2) { initial, first, second };
const Shift = d.Change.Shift;
const Expr = packed struct {
    origin: Origin,
    shift: Shift = .same,

    fn is(self: Expr, origin: Origin, shift: Shift) bool {
        return self.origin == origin and self.shift == shift;
    }
};
const Value = union(enum) { unit, cell: u8, callback, bit: bool, number: Expr, function: u8 };
const Control = law.Control(Value);

fn boolean(b: bool) Value {
    return .{ .bit = b };
}

fn natural(n: Expr) Value {
    return .{ .number = n };
}

const Inputs = packed struct(u4) {
    initial_zero: bool,
    first_odd: bool,
    reply_one: bool,
    reply_two: bool,
};

const Trace = struct {
    cells: [1]Value = .{natural(.{ .origin = .initial })},
    calls: usize = 0,
    exposed: [2]Expr = undefined,
    inputs: Inputs,

    fn invoke(self: *Trace, callback: Value, arg: Value) !Value {
        if (callback != .callback or arg.bit or self.calls == 2)
            return error.Unsupported;
        self.exposed[self.calls] = self.cells[0].number;
        self.calls += 1;
        self.cells[0] = natural(.{ .origin = if (self.calls == 1) .first else .second });
        return boolean(if (self.calls == 1) self.inputs.reply_one else self.inputs.reply_two);
    }

    fn apply(self: *const Trace, step: d.Number, input: Expr) !Value {
        if (input.shift != .same or input.origin == .second) return error.Unsupported;
        const zero: ?bool = if (input.origin == .initial) self.inputs.initial_zero else null;
        const odd: ?bool = if (input.origin == .first) self.inputs.first_odd else null;
        if (step.rule != .change)
            return boolean(step.testBit(zero, odd) orelse return error.Unsupported);
        return natural(.{
            .origin = input.origin,
            .shift = step.rule.change.shift(zero) orelse return error.Unsupported,
        });
    }

    fn observe(self: *Trace, slots: []const Value, op: d.Op) !Value {
        if (law.local(op, slots, &self.cells)) |value| return value;
        if (law.number(op)) |step| return self.apply(step, slots[step.input].number);
        return error.Unsupported;
    }

    fn classify(self: Trace, unary: bool) !Offer {
        const cell = self.cells[0].number;
        if (unary) {
            if (self.calls != 0 or !cell.is(.initial, .increase)) return error.Unsupported;
            return .up;
        }
        if (self.calls == 0) return error.Unsupported;
        const before: Shift = if (self.inputs.initial_zero) .same else .decrease;
        const after: Shift = if (self.inputs.initial_zero) .increase else .same;
        if (self.calls == 1 and self.exposed[0].is(.initial, before) and cell.is(.first, after))
            return .down;
        if (!self.exposed[0].is(.initial, .same)) return error.Unsupported;
        if (self.inputs.first_odd) {
            if (self.calls != 2 or !self.exposed[1].is(.first, .same) or !cell.is(.second, .same))
                return error.Unsupported;
        } else if (self.calls != 1 or !cell.is(.first, .same)) return error.Unsupported;
        return .visit;
    }
};

const Closure = struct { block: usize, capture: Value };
const Frame = struct { block: *const d.Block, base: usize, pc: usize = 0 };
const Stack = struct {
    frames: [32]Frame = undefined,
    slots: [256]Value = undefined,
    closures: [256]Closure = undefined,
    depth: usize = 0,
    count: usize = 0,

    fn enter(
        self: *Stack,
        index: usize,
        base: usize,
        block: *const d.Block,
        capture: Value,
        arg: Value,
    ) !void {
        if (index == self.frames.len or
            block.first() + block.body.len > self.slots.len - base) return error.Exhausted;
        self.frames[index] = .{ .block = block, .base = base };
        Control.bind(block, self.slots[base..], capture, arg);
        self.depth = index + 1;
    }

    fn execute(self: *Stack, program: anytype, trace: *Trace, limits: *Limits) !void {
        for (0..@min(limits.max_edges, 4096)) |_| {
            try limits.charge(1);
            const f = &self.frames[self.depth - 1];
            const step = Control.next(
                f,
                self.depth,
                &self.slots,
                &self.closures,
                &self.count,
            ) catch |err| switch (err) {
                error.NoSpace => return error.Exhausted,
            };
            switch (step) {
                .closed => {},
                .enter => |jump| try self.enter(
                    jump.index,
                    jump.base,
                    program.blockRef(jump.block).?,
                    jump.capture,
                    jump.argument,
                ),
                .callback => |call| {
                    const answer = try trace.invoke(call.callee, call.argument);
                    Control.put(f, &self.slots, answer);
                },
                .instruction => |op| {
                    const slots = self.slots[f.base..][0 .. f.block.first() + f.pc];
                    Control.put(f, &self.slots, try trace.observe(slots, op));
                },
                .returned => |v| {
                    if (Control.pop(&self.frames, &self.depth, &self.slots, v)) |result| {
                        if (result.bit) return error.Unsupported;
                        return;
                    }
                },
            }
        }
        return error.Exhausted;
    }
};

pub fn classify(program: anytype, root: usize, limits: *Limits) !Offer {
    try limits.charge(1);
    const b = program.blockRef(root) orelse return error.Unsupported;
    if (b.capture == null or b.capture.? != .natural_cell) return error.Unsupported;
    const sig = program.signature(b.signature).?;
    if (sig.output != .bit) return error.Unsupported;
    const arg: Value = switch (sig.input) {
        .bit => boolean(false),
        .function => |id| blk: {
            const callback = program.signature(id).?;
            if (callback.input != .bit or callback.output != .bit) return error.Unsupported;
            break :blk .callback;
        },
        else => return error.Unsupported,
    };
    if (limits.max_frontier_bytes < @sizeOf(Stack)) return error.Exhausted;
    var result: ?Offer = null;
    const assignments: usize = if (sig.input == .bit) 2 else 16;
    for (0..assignments) |bits| {
        var stack = Stack{};
        var trace = Trace{ .inputs = @bitCast(@as(u4, @intCast(bits))) };
        try stack.enter(0, 0, b, .{ .cell = 0 }, arg);
        try stack.execute(program, &trace, limits);
        const offer = try trace.classify(sig.input == .bit);
        if (result != null and result.? != offer) return error.Unsupported;
        result = offer;
    }
    try limits.charge(0);
    return result.?;
}
