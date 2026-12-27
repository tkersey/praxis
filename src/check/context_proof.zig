const std = @import("std");
const d = @import("praxis_data");
const law = @import("law");
const Allocator = std.mem.Allocator;
const Limits = d.DerivationLimits;
const Late = law.context.Late;
const invalid = error.InvalidCertificate;

const Rows = struct {
    bytes: []u8,
    slots: []align(1) u32,
    keys: []u8,
    width: usize,
    count: usize = 0,

    fn init(alloc: Allocator, capacity: usize, width: usize, held: usize, limits: *Limits) !Rows {
        const entries = 2 * @as(u64, capacity);
        const index_size = entries * @sizeOf(u32);
        const size = index_size + (@as(u64, capacity) + 1) * width;
        if (size > limits.max_frontier_bytes - held) return error.Exhausted;
        try limits.charge(entries);
        const bytes = try alloc.alloc(u8, @intCast(size));
        const slots = std.mem.bytesAsSlice(u32, bytes[0..@intCast(index_size)]);
        @memset(slots, 0);
        return .{
            .bytes = bytes,
            .slots = slots,
            .keys = bytes[@intCast(index_size)..],
            .width = width,
        };
    }

    fn row(self: Rows, i: usize) []u8 {
        return self.keys[i * self.width ..][0..self.width];
    }

    fn intern(self: *Rows, limits: *Limits) !u32 {
        const key = self.row(self.count);
        try limits.charge(self.width);
        var i: usize = @intCast(std.hash.Wyhash.hash(0, key) % self.slots.len);
        while (self.slots[i] != 0) : (i = (i + 1) % self.slots.len) {
            try limits.charge(self.width);
            const id = self.slots[i] - 1;
            if (std.mem.eql(u8, key, self.row(id))) return id;
        }
        if (self.count == self.slots.len / 2) return invalid;
        self.count += 1;
        self.slots[i] = @intCast(self.count);
        return @intCast(self.count - 1);
    }
};

fn scan(table: u8, controls: u8, letter: u8, state: u8) u8 {
    if (state == 2) return 2;
    const control = state / 3;
    const radix = 2 * controls;
    var digits = table;
    for (0..letter * controls + control) |_| digits /= radix;
    const digit = digits % radix;
    const matches = state % 3 + @as(u8, @intFromBool(digit >= controls));
    if (matches == 2) return 2;
    return 3 * (digit % controls) + matches;
}

fn edges(m: d.Machine, id: usize) []const d.Edge {
    return m.edges[id * m.action_count ..][0..m.action_count];
}

fn simulate(
    alloc: Allocator,
    source: Late,
    machine: d.Machine,
    classes: []const u32,
    limits: *Limits,
) !usize {
    const open = classes[0 .. classes.len - 1];
    const terminal = machine.states.len - 1;
    if (classes[open.len] != terminal) return invalid;
    try limits.charge(machine.action_count);
    for (edges(machine, terminal)) |edge| {
        if (edge.output != 3 or edge.target != terminal) return invalid;
    }

    var tuples = try Rows.init(alloc, open.len, source.tables.len, 0, limits);
    defer alloc.free(tuples.bytes);
    @memset(tuples.row(0), 0);
    _ = try tuples.intern(limits);
    var seen: usize = 0;
    for (open, 0..) |id, i| {
        try limits.charge(machine.action_count);
        if (i >= tuples.count or id > seen or id >= terminal) return invalid;
        if (id == seen) seen += 1;
        const current = tuples.row(i);
        const actions = edges(machine, id);
        for (actions[2..], current) |edge, state| {
            const answer: u32 = if (state == 2) 2 else 1;
            if (edge.output != answer or edge.target != terminal) return invalid;
        }
        for (actions[0..2], 0..) |edge, letter| {
            try limits.charge(source.tables.len);
            for (tuples.row(tuples.count), current, source.tables) |*next, state, table| {
                next.* = scan(table, source.controls, @intCast(letter), state);
            }
            const successor = try tuples.intern(limits);
            if (edge.output != 0 or edge.target != open[successor]) return invalid;
        }
    }
    if (seen != terminal) return invalid;
    return tuples.bytes.len;
}

fn signature(machine: d.Machine, id: usize, key: []u8) void {
    @memset(key, 0);
    const pushes = edges(machine, id)[0..2];
    const a = pushes[0].target;
    const b = pushes[1].target;
    const after_a = edges(machine, a);
    const after_b = edges(machine, b);
    var bit: usize = 0;
    for ([_]usize{
        id,
        a,
        b,
        after_a[0].target,
        after_a[1].target,
        after_b[0].target,
        after_b[1].target,
    }) |suffix| {
        for (edges(machine, suffix)[2..]) |edge| {
            if (edge.output == 2) key[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
            bit += 1;
        }
    }
}

fn separate(alloc: Allocator, machine: d.Machine, limits: *Limits) !usize {
    const n = machine.states.len - 1;
    const bytes = @as(u64, n) * 2 * @sizeOf(u32);
    if (bytes > limits.max_frontier_bytes) return error.Exhausted;
    const storage = try alloc.alloc(u8, @intCast(bytes));
    defer alloc.free(storage);
    const labels = std.mem.bytesAsSlice(u32, storage);
    var current = labels[0..n];
    var next = labels[n..];
    const width = @max(3 * @sizeOf(u32), (7 * @as(usize, machine.action_count - 2) + 7) / 8);
    var keys = try Rows.init(alloc, n, width, storage.len, limits);
    defer alloc.free(keys.bytes);
    for (current, 0..) |*label, i| {
        try limits.charge(7 * @as(u64, machine.action_count));
        signature(machine, i, keys.row(keys.count));
        label.* = try keys.intern(limits);
    }
    while (keys.count < n) {
        const previous = keys.count;
        try limits.charge(keys.slots.len);
        @memset(keys.slots, 0);
        keys.count = 0;
        keys.width = 3 * @sizeOf(u32);
        for (next, 0..) |*label, i| {
            const actions = edges(machine, i);
            const key = [_]u32{
                current[i],
                current[actions[0].target],
                current[actions[1].target],
            };
            @memcpy(keys.row(keys.count), std.mem.asBytes(&key));
            label.* = try keys.intern(limits);
        }
        if (keys.count == previous) return invalid;
        std.mem.swap(@TypeOf(current), &current, &next);
    }
    return storage.len + keys.bytes.len;
}

pub fn verifyLate(
    alloc: Allocator,
    source: Late,
    machine: d.Machine,
    classes: []const u32,
    limits: *Limits,
) !usize {
    try limits.charge(1);
    source.validate() catch return invalid;
    if (machine.action_count != source.tables.len + 2 or
        classes.len < 2 or
        classes.len > std.math.maxInt(u32))
    {
        return invalid;
    }
    if (machine.states.len < 2 or machine.states.len > classes.len) return invalid;
    if (machine.edges.len != @as(u64, machine.states.len) * machine.action_count) return invalid;
    if (classes.len > limits.max_states or
        @as(u64, classes.len) * machine.action_count > limits.max_edges)
    {
        return error.Exhausted;
    }
    for (machine.states, 0..) |state, i| {
        try limits.charge(1);
        if (state.view != 0 or state.sort != @intFromBool(i == machine.states.len - 1)) {
            return invalid;
        }
    }
    const replay = try simulate(alloc, source, machine, classes, limits);
    const refinement = try separate(alloc, machine, limits);
    try limits.charge(0);
    return @max(replay, refinement);
}
