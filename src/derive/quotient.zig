const std = @import("std");
const d = @import("praxis_data");
const Allocator = std.mem.Allocator;
const none = std.math.maxInt(u32);

pub const Error = error{ InvalidMachine, InvalidCertificate, Exhausted, OutOfMemory };

pub const Limits = struct {
    max_states: usize = 1 << 20,
    max_edges: usize = 1 << 24,
    max_work: u64 = 1 << 32,
    max_frontier_bytes: usize = 64 << 20,
    max_proof_bytes: usize = 64 << 20,
    max_pairs: usize = 1 << 20,
    expired: ?*const std.atomic.Value(bool) = null,

    pub fn charge(self: *Limits, cost: u64) Error!void {
        if (self.expired) |signal| if (signal.load(.monotonic)) return error.Exhausted;
        if (self.max_work < cost) return error.Exhausted;
        self.max_work -= cost;
    }
};

pub const Round = struct {
    count: u32,
    classes: []const u32,
};

pub const Result = struct {
    allocator: Allocator,
    machine: d.Machine,
    classes: []const u32,
    rounds: []const Round,

    pub fn deinit(self: *Result) void {
        const alloc = self.allocator;
        alloc.free(self.machine.states);
        alloc.free(self.machine.edges);
        for (self.rounds) |round| alloc.free(round.classes);
        alloc.free(self.rounds);
        self.* = undefined;
    }
};

fn checkShape(m: d.Machine) Error!void {
    if (m.states.len == 0 or m.states.len > none) return error.InvalidMachine;
    const len = std.math.mul(usize, m.states.len, m.action_count) catch return error.InvalidMachine;
    if (m.edges.len != len) return error.InvalidMachine;
    for (m.edges) |edge| if (edge.target >= m.states.len) return error.InvalidMachine;
}

fn start(m: d.Machine, limits: Limits) Error!Limits {
    if (m.states.len > limits.max_states or m.edges.len > limits.max_edges) return error.Exhausted;
    var work = limits;
    try work.charge(m.edges.len);
    try checkShape(m);
    return work;
}

fn row(m: d.Machine, i: usize) []const d.Edge {
    const base = i * m.action_count;
    return m.edges[base..][0..m.action_count];
}

fn reserveOne(alloc: Allocator, list: anytype, limit: usize) Error!void {
    const len = list.items.len;
    if (len >= limit) return error.Exhausted;
    if (len == list.capacity) {
        try list.ensureTotalCapacityPrecise(alloc, @min(limit, 2 * len + 1));
    }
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
    var work = try start(raw, limits);
    const n = raw.states.len;
    if (n > limits.max_frontier_bytes / (3 * @sizeOf(u32))) return error.Exhausted;
    const round_bytes = @sizeOf(Round) + n * @sizeOf(u32);
    const max_rounds = @min(n, limits.max_proof_bytes / round_bytes);
    if (max_rounds == 0) return error.Exhausted;
    const scratch = try alloc.alloc(u32, 3 * n);
    defer alloc.free(scratch);
    const classes = scratch[2 * n ..];
    var rounds: std.ArrayList(Round) = .empty;
    defer rounds.deinit(alloc);
    errdefer for (rounds.items) |round| alloc.free(round.classes);

    var signatures = Signatures{ .raw = raw, .previous = null };
    while (true) {
        const count = try signatures.intern(scratch[0..n], scratch[n .. 2 * n], classes, &work);
        if (signatures.previous) |old| {
            try work.charge(n);
            if (std.mem.eql(u32, old, classes)) break;
        }
        try reserveOne(alloc, &rounds, max_rounds);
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
        .rounds = try rounds.toOwnedSlice(alloc),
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
    queue: std.ArrayList(Pair) = .empty,
    capacity: usize,
    work: Limits,

    fn enqueue(self: *Search, left: u32, right: u32, parent: u32, action: u16) Error!void {
        if (left == right) return;
        const lo = @min(left, right);
        const hi = @max(left, right);
        const head = &self.buckets[@intCast(std.hash.int((@as(u64, lo) << 32) | hi) % self.buckets.len)];
        var j = head.*;
        while (j != none) {
            try self.work.charge(1);
            const pair = self.queue.items[j];
            if (pair.lo == lo and pair.hi == hi) return;
            j = pair.next;
        }
        const len = self.queue.items.len;
        try reserveOne(self.allocator, &self.queue, self.capacity);
        self.queue.appendAssumeCapacity(.{ .lo = lo, .hi = hi, .action = action, .parent = parent, .next = head.* });
        head.* = @intCast(len);
    }

    fn path(self: *Search, index: u32, last: u16) Error![]const u16 {
        var len: usize = 1;
        var i = index;
        while (self.queue.items[i].parent != none) : (i = self.queue.items[i].parent) {
            try self.work.charge(1);
            len += 1;
        }
        if (len > self.work.max_proof_bytes / @sizeOf(u16)) return error.Exhausted;
        try self.work.charge(2 * @as(u64, len));
        const actions = try self.allocator.alloc(u16, len);
        actions[len - 1] = last;
        i = index;
        while (self.queue.items[i].parent != none) : (i = self.queue.items[i].parent) {
            len -= 1;
            actions[len - 1] = self.queue.items[i].action;
        }
        return actions;
    }
};

pub fn separate(alloc: Allocator, machine: d.Machine, left: u32, right: u32, limits: Limits) Error!?Witness {
    var work = try start(machine, limits);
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
    defer search.queue.deinit(alloc);
    try search.enqueue(left, right, none, 0);
    var i: u32 = 0;
    while (i < search.queue.items.len) : (i += 1) {
        const pair = search.queue.items[i];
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
