const std = @import("std");
const d = @import("praxis_data");
const Allocator = std.mem.Allocator;
const none = std.math.maxInt(u32);

pub const Error = error{ InvalidMachine, InvalidCertificate, Exhausted, OutOfMemory };

pub const Limits = d.DerivationLimits;

pub const Round = struct {
    count: u32,
    classes: []const u32,
};

pub const Result = struct {
    allocator: Allocator,
    machine: d.Machine,
    classes: []const u32,
    rounds: []const Round,
    round_capacity: usize,

    pub fn deinit(self: *Result) void {
        const alloc = self.allocator;
        alloc.free(self.machine.states);
        alloc.free(self.machine.edges);
        for (self.rounds) |round| alloc.free(round.classes);
        alloc.free(self.rounds.ptr[0..self.round_capacity]);
        self.* = undefined;
    }
};

fn checkShape(m: d.Machine) Error!void {
    if (m.states.len == 0 or m.states.len > none) return error.InvalidMachine;
    const len = std.math.mul(usize, m.states.len, m.action_count) catch return error.InvalidMachine;
    if (m.edges.len != len) return error.InvalidMachine;
    for (m.edges) |edge| if (edge.target >= m.states.len) return error.InvalidMachine;
}

fn start(m: d.Machine, limits: *Limits) Error!void {
    if (m.states.len > limits.max_states or m.edges.len > limits.max_edges) return error.Exhausted;
    try limits.charge(m.edges.len);
    try checkShape(m);
}

fn row(m: d.Machine, i: usize) []const d.Edge {
    const base = i * m.action_count;
    return m.edges[base..][0..m.action_count];
}

pub fn verify(raw: d.Machine, machine: d.Machine, classes: []const u32) Error!void {
    try checkShape(raw);
    try checkShape(machine);
    if (raw.action_count != machine.action_count or raw.states.len != classes.len) return error.InvalidCertificate;
    var seen: u32 = 0;
    for (classes, 0..) |q, i| {
        if (q > seen or q >= machine.states.len) return error.InvalidCertificate;
        if (q == seen) seen += 1;
        if (!std.meta.eql(raw.states[i], machine.states[q])) return error.InvalidCertificate;
        for (row(raw, i), row(machine, q)) |source, emitted| {
            if (source.output != emitted.output or classes[source.target] != emitted.target) return error.InvalidCertificate;
        }
    }
    if (seen != machine.states.len) return error.InvalidCertificate;
}

const Signatures = struct {
    raw: d.Machine,
    previous: ?[]const u32,

    fn hash(self: Signatures, i: usize) u64 {
        if (self.previous) |old| {
            var key: u64 = old[i];
            for (row(self.raw, i)) |edge| {
                key = std.hash.int(key) ^ (@as(u64, edge.output) << 32) ^ old[edge.target];
            }
            return key;
        }
        const state = self.raw.states[i];
        return (@as(u64, state.sort) << 32) | state.view;
    }

    fn equal(self: Signatures, i: usize, j: usize) bool {
        const old = self.previous orelse return std.meta.eql(self.raw.states[i], self.raw.states[j]);
        if (old[i] != old[j]) return false;
        for (row(self.raw, i), row(self.raw, j)) |a, b| {
            if (a.output != b.output or old[a.target] != old[b.target]) return false;
        }
        return true;
    }

    fn intern(self: Signatures, buckets: []u32, next: []u32, classes: []u32, work: *Limits) Error!u32 {
        const cost: u64 = if (self.previous == null) 1 else 1 + @as(u64, self.raw.action_count);
        try work.charge(buckets.len);
        @memset(buckets, none);
        var count: u32 = 0;
        for (classes, 0..) |*class, i| {
            try work.charge(cost);
            const head = &buckets[@intCast(std.hash.int(self.hash(i)) % buckets.len)];
            var j = head.*;
            while (j != none) : (j = next[j]) {
                try work.charge(cost);
                if (self.equal(i, j)) {
                    class.* = classes[j];
                    break;
                }
            } else {
                next[i] = head.*;
                head.* = @intCast(i);
                class.* = count;
                count += 1;
            }
        }
        return count;
    }
};

pub fn minimize(alloc: Allocator, raw: d.Machine, limits: Limits) Error!Result {
    var budget = limits;
    return minimizeWithin(alloc, raw, &budget);
}

pub fn minimizeWithin(alloc: Allocator, raw: d.Machine, work: *Limits) Error!Result {
    try start(raw, work);
    const n = raw.states.len;
    if (n > work.max_frontier_bytes / (3 * @sizeOf(u32))) return error.Exhausted;
    const round_bytes = @sizeOf(Round) + n * @sizeOf(u32);
    const max_rounds = @min(n, work.max_proof_bytes / round_bytes);
    if (max_rounds == 0) return error.Exhausted;
    const scratch = try alloc.alloc(u32, 3 * n);
    defer alloc.free(scratch);
    const classes = scratch[2 * n ..];
    const replacement_bytes = max_rounds * @sizeOf(Round);
    const last_growable = (work.max_proof_bytes - replacement_bytes) / round_bytes;
    var rounds: std.ArrayList(Round) = .empty;
    errdefer rounds.deinit(alloc);
    errdefer for (rounds.items) |round| alloc.free(round.classes);

    var signatures = Signatures{ .raw = raw, .previous = null };
    while (true) {
        const count = try signatures.intern(scratch[0..n], scratch[n .. 2 * n], classes, work);
        if (signatures.previous) |old| {
            try work.charge(n);
            if (std.mem.eql(u32, old, classes)) break;
        }
        if (rounds.items.len == max_rounds) return error.Exhausted;
        if (rounds.items.len == rounds.capacity) {
            const next = @min(max_rounds, 2 * rounds.capacity + 1);
            try rounds.ensureTotalCapacityPrecise(alloc, if (next > last_growable) max_rounds else next);
        }
        try work.charge(n);
        const saved = try alloc.dupe(u32, classes);
        rounds.appendAssumeCapacity(.{ .count = count, .classes = saved });
        signatures.previous = saved;
    }

    const final = rounds.items[rounds.items.len - 1];
    const edge_count = @as(usize, final.count) * raw.action_count;
    try work.charge(2 * @as(u64, n) + raw.edges.len);
    try work.charge(2 * @as(u64, edge_count) + raw.edges.len);
    const states = try alloc.alloc(d.State, final.count);
    errdefer alloc.free(states);
    const edges = try alloc.alloc(d.Edge, edge_count);
    errdefer alloc.free(edges);
    var seen: usize = 0;
    for (classes, 0..) |q, i| {
        if (q != seen) continue;
        states[q] = raw.states[i];
        const base = seen * raw.action_count;
        for (row(raw, i), 0..) |edge, a| {
            edges[base + a] = .{ .output = edge.output, .target = classes[edge.target] };
        }
        seen += 1;
    }
    const machine = d.Machine{ .states = states, .edges = edges, .action_count = raw.action_count };
    try verify(raw, machine, final.classes);
    try work.charge(0);
    return .{
        .allocator = alloc,
        .machine = machine,
        .classes = final.classes,
        .rounds = rounds.items,
        .round_capacity = rounds.capacity,
    };
}

pub const Witness = struct {
    allocator: Allocator,
    actions: []const u16,

    pub fn deinit(self: *Witness) void {
        self.allocator.free(self.actions);
        self.* = undefined;
    }
};

fn replay(m: d.Machine, left: u32, right: u32, actions: []const u16) Error!void {
    var l = left;
    var r = right;
    for (actions, 0..) |a, i| {
        if (a >= m.action_count or !std.meta.eql(m.states[l], m.states[r])) return error.InvalidCertificate;
        const x = row(m, l)[a];
        const y = row(m, r)[a];
        if (x.output != y.output) {
            if (i + 1 != actions.len) return error.InvalidCertificate;
            return;
        }
        l = x.target;
        r = y.target;
    }
    if (std.meta.eql(m.states[l], m.states[r])) return error.InvalidCertificate;
}

const Pair = struct {
    lo: u32,
    hi: u32,
    parent: u32,
    action: u16,
    next: u32,
};

const Search = struct {
    allocator: Allocator,
    buckets: []u32,
    blocks: [32][]Pair = @splat(&.{}),
    len: u32 = 0,
    capacity: usize,
    work: Limits,

    fn deinit(self: *Search) void {
        var n: usize = self.blocks.len;
        while (n != 0) {
            n -= 1;
            if (self.blocks[n].len != 0) self.allocator.free(self.blocks[n]);
        }
    }

    const Slot = struct {
        block: u5,
        offset: u32,

        fn at(i: u32) Slot {
            const block = std.math.log2_int(u32, i + 1);
            return .{ .block = block, .offset = i + 1 - (@as(u32, 1) << block) };
        }
    };

    fn get(self: *const Search, i: u32) Pair {
        const slot = Slot.at(i);
        return self.blocks[slot.block][slot.offset];
    }

    fn enqueue(self: *Search, left: u32, right: u32, parent: u32, action: u16) Error!void {
        if (left == right) return;
        const lo = @min(left, right);
        const hi = @max(left, right);
        const head = &self.buckets[@intCast(std.hash.int((@as(u64, lo) << 32) | hi) % self.buckets.len)];
        var j = head.*;
        while (j != none) {
            try self.work.charge(1);
            const pair = self.get(j);
            if (pair.lo == lo and pair.hi == hi) return;
            j = pair.next;
        }
        if (self.len >= self.capacity) return error.Exhausted;
        const slot = Slot.at(self.len);
        if (slot.offset == 0) {
            const count = @min(self.len + 1, self.capacity - self.len);
            self.blocks[slot.block] = try self.allocator.alloc(Pair, count);
        }
        self.blocks[slot.block][slot.offset] = .{ .lo = lo, .hi = hi, .action = action, .parent = parent, .next = head.* };
        head.* = self.len;
        self.len += 1;
    }

    fn path(self: *Search, index: u32, last: u16) Error![]const u16 {
        var len: usize = 1;
        var i = index;
        while (self.get(i).parent != none) : (i = self.get(i).parent) {
            try self.work.charge(1);
            len += 1;
        }
        if (len > self.work.max_proof_bytes / @sizeOf(u16)) return error.Exhausted;
        try self.work.charge(2 * @as(u64, len));
        const actions = try self.allocator.alloc(u16, len);
        actions[len - 1] = last;
        i = index;
        while (self.get(i).parent != none) : (i = self.get(i).parent) {
            len -= 1;
            actions[len - 1] = self.get(i).action;
        }
        return actions;
    }
};

pub fn separate(alloc: Allocator, machine: d.Machine, left: u32, right: u32, limits: Limits) Error!?Witness {
    var work = limits;
    try start(machine, &work);
    const n = machine.states.len;
    if (left >= n or right >= n) return error.InvalidMachine;
    try work.charge(1);
    if (left == right) return null;
    if (!std.meta.eql(machine.states[left], machine.states[right])) {
        try replay(machine, left, right, &.{});
        return .{ .allocator = alloc, .actions = &.{} };
    }
    if (machine.action_count == 0) return null;
    const count = @min(n, limits.max_pairs, limits.max_frontier_bytes / (@sizeOf(Pair) + @sizeOf(u32)));
    if (count == 0) return error.Exhausted;
    const bytes = limits.max_frontier_bytes - count * @sizeOf(u32);
    try work.charge(count);
    const buckets = try alloc.alloc(u32, count);
    defer alloc.free(buckets);
    @memset(buckets, none);
    var search = Search{
        .allocator = alloc,
        .buckets = buckets,
        .capacity = @min(limits.max_pairs, none, bytes / @sizeOf(Pair)),
        .work = work,
    };
    defer search.deinit();
    try search.enqueue(left, right, none, 0);
    var i: u32 = 0;
    while (i < search.len) : (i += 1) {
        const pair = search.get(i);
        const xs = row(machine, pair.lo);
        const ys = row(machine, pair.hi);
        for (xs, ys, 0..) |x, y, a| {
            try search.work.charge(1);
            if (x.output != y.output or !std.meta.eql(machine.states[x.target], machine.states[y.target])) {
                const actions = try search.path(i, @intCast(a));
                errdefer alloc.free(actions);
                try replay(machine, left, right, actions);
                try search.work.charge(0);
                return .{ .allocator = alloc, .actions = actions };
            }
        }
        for (xs, ys, 0..) |x, y, a| {
            try search.work.charge(1);
            try search.enqueue(x.target, y.target, i, @intCast(a));
        }
    }
    try search.work.charge(0);
    return null;
}
