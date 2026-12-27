const std = @import("std");
const Workspace = @import("workspace.zig");
const d = @import("praxis_data");
const Allocator = std.mem.Allocator;
const none = std.math.maxInt(u32);

pub const Error = error{ InvalidMachine, InvalidCertificate, Exhausted, OutOfMemory };

pub const Limits = d.DerivationLimits;

pub const Round = struct {
    count: u32,
    classes: []const u32 align(@alignOf(u32)),
};

const Staged = [8]Round;

fn releaseMaps(alloc: Allocator, rounds: []const Round) void {
    var it = std.mem.reverseIterator(rounds);
    while (it.next()) |round| alloc.free(round.classes);
}

fn releaseProof(alloc: Allocator, rounds: []const Round, capacity: usize) void {
    var staging: Staged = undefined;
    const prefix = staging[0..@min(rounds.len, staging.len)];
    @memcpy(prefix, rounds[0..prefix.len]);
    releaseMaps(alloc, rounds[prefix.len..]);
    alloc.free(rounds.ptr[0..capacity]);
    releaseMaps(alloc, prefix);
}

pub const Result = struct {
    allocator: Allocator,
    machine: d.Machine,
    classes: []const u32,
    rounds: []const Round,
    round_capacity: usize,
    frontier_bytes: usize = 0,
    storage: ?[]u8 = null,

    pub fn deinit(self: *Result) void {
        const alloc = self.allocator;
        if (self.storage) |bytes| {
            alloc.free(bytes);
            self.* = undefined;
            return;
        }
        alloc.free(self.machine.edges);
        alloc.free(self.machine.states);
        releaseProof(alloc, self.rounds, self.round_capacity);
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
    if (raw.action_count != machine.action_count or raw.states.len != classes.len) {
        return error.InvalidCertificate;
    }
    var seen: u32 = 0;
    for (classes, 0..) |q, i| {
        if (q > seen or q >= machine.states.len) return error.InvalidCertificate;
        if (q == seen) seen += 1;
        if (!std.meta.eql(raw.states[i], machine.states[q])) return error.InvalidCertificate;
        for (row(raw, i), row(machine, q)) |source, emitted| {
            if (source.output != emitted.output or classes[source.target] != emitted.target) {
                return error.InvalidCertificate;
            }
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
        const old = self.previous orelse {
            return std.meta.eql(self.raw.states[i], self.raw.states[j]);
        };
        if (old[i] != old[j]) return false;
        for (row(self.raw, i), row(self.raw, j)) |a, b| {
            if (a.output != b.output or old[a.target] != old[b.target]) return false;
        }
        return true;
    }

    fn intern(
        self: Signatures,
        alloc: Allocator,
        classes: []u32,
        capacity: usize,
        work: *Limits,
    ) Error!u32 {
        const scratch = try alloc.alloc(u32, 2 * classes.len);
        defer alloc.free(scratch);
        const buckets = scratch[0..classes.len];
        const next = scratch[classes.len..];
        const cost: u64 = if (self.previous == null) 1 else 1 + @as(u64, self.raw.action_count);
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
                // Every later signature includes this class, so it cannot
                // disappear in a subsequent refinement.
                if (count == capacity) return error.Exhausted;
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
    return minimizeFor(alloc, raw, work, .output);
}

const Storage = enum { output, staged_input, intermediate };

/// Ordinary output borrows the input. A staged input counts against the
/// frontier. An intermediate keeps both graphs live through verification.
pub fn minimizeFor(
    alloc: Allocator,
    raw: d.Machine,
    work: *Limits,
    comptime storage: Storage,
) Error!Result {
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try refine(workspace.allocator(), raw, work, storage);
    workspace.finish(&result);
    return result;
}

fn buildQuotientMachine(
    alloc: Allocator,
    raw: d.Machine,
    final: Round,
) Error!d.Machine {
    const edge_count = @as(usize, final.count) * raw.action_count;
    const states = try alloc.alloc(d.State, final.count);
    errdefer alloc.free(states);
    const edges = try alloc.alloc(d.Edge, edge_count);
    errdefer alloc.free(edges);
    var seen: usize = 0;
    for (final.classes, 0..) |q, i| {
        if (q != seen) continue;
        states[q] = raw.states[i];
        const base = seen * raw.action_count;
        for (row(raw, i), 0..) |edge, a| {
            edges[base + a] = .{
                .output = edge.output,
                .target = final.classes[edge.target],
            };
        }
        seen += 1;
    }
    std.debug.assert(seen == final.count);
    return .{ .states = states, .edges = edges, .action_count = raw.action_count };
}

const RefineBudget = struct {
    stride: usize,
    held: usize,
    row_scratch: usize,
    capacity: usize,
    max_rounds: usize,

    fn compute(raw: d.Machine, work: *Limits, comptime storage: Storage) Error!RefineBudget {
        try start(raw, work);
        const n = raw.states.len;
        const stride = @sizeOf(d.State) + @as(usize, raw.action_count) * @sizeOf(d.Edge);
        if (storage != .output and n > work.max_frontier_bytes / stride) return error.Exhausted;
        const held = if (storage == .output) 0 else n * stride;
        const available = work.max_frontier_bytes - held;
        const row_scratch = 3 * @sizeOf(u32);
        if (n > available / row_scratch) return error.Exhausted;
        const capacity = if (storage == .intermediate) available / stride else n;
        if (capacity == 0) return error.Exhausted;
        const round_bytes = @sizeOf(Round) + n * @sizeOf(u32);
        const max_rounds = @min(n, work.max_proof_bytes / round_bytes);
        if (max_rounds == 0) return error.Exhausted;
        return .{
            .stride = stride,
            .held = held,
            .row_scratch = row_scratch,
            .capacity = capacity,
            .max_rounds = max_rounds,
        };
    }
};

fn refine(
    alloc: Allocator,
    raw: d.Machine,
    work: *Limits,
    comptime storage: Storage,
) Error!Result {
    const budget = try RefineBudget.compute(raw, work, storage);
    const n = raw.states.len;
    var staging: Staged = undefined;
    var rounds: []Round = &staging;
    var len: usize = 0;
    errdefer if (rounds.ptr == &staging)
        releaseMaps(alloc, rounds[0..len])
    else
        releaseProof(alloc, rounds[0..len], rounds.len);

    var signatures = Signatures{ .raw = raw, .previous = null };
    for (0..budget.max_rounds + 1) |_| {
        try work.charge(n); // Clear the signature buckets before filling this round.
        if (len == staging.len) {
            const reserved = @min(budget.max_rounds, len + (n - staging[len - 1].count));
            rounds = try alloc.alloc(Round, reserved);
            @memcpy(rounds[0..len], &staging);
        }
        const classes = try alloc.alloc(u32, n);
        errdefer alloc.free(classes);
        const count = try signatures.intern(alloc, classes, budget.capacity, work);
        if (signatures.previous) |old| {
            try work.charge(n);
            if (std.mem.eql(u32, old, classes)) {
                alloc.free(classes);
                break;
            }
        }
        if (len == budget.max_rounds) return error.Exhausted;
        try work.charge(n);
        rounds[len] = .{ .count = count, .classes = classes };
        len += 1;
        signatures.previous = classes;
    }
    const final = rounds[len - 1];
    const edge_count = @as(usize, final.count) * raw.action_count;
    var peak = n * budget.row_scratch;
    if (storage == .intermediate) peak = @max(peak, final.count * budget.stride);
    try work.charge(2 * @as(u64, n) + raw.edges.len);
    try work.charge(2 * @as(u64, edge_count) + raw.edges.len);
    if (len < staging.len) rounds = try alloc.dupe(Round, staging[0..len]);
    const machine = try buildQuotientMachine(alloc, raw, final);
    errdefer {
        alloc.free(machine.states);
        alloc.free(machine.edges);
    }
    try verify(raw, machine, final.classes);
    try work.charge(0);
    return .{
        .allocator = alloc,
        .machine = machine,
        .classes = final.classes,
        .rounds = rounds[0..len],
        .round_capacity = rounds.len,
        .frontier_bytes = budget.held + peak,
    };
}

pub const Witness = struct {
    allocator: Allocator,
    actions: []const u16,
    storage: ?[]u8 = null,

    pub fn deinit(self: *Witness) void {
        if (self.storage) |bytes| {
            self.allocator.free(bytes);
        } else {
            self.allocator.free(self.actions);
        }
        self.* = undefined;
    }
};

fn replay(m: d.Machine, left: u32, right: u32, actions: []const u16) Error!void {
    var l = left;
    var r = right;
    for (actions, 0..) |a, i| {
        if (a >= m.action_count or !std.meta.eql(m.states[l], m.states[r])) {
            return error.InvalidCertificate;
        }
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
    workspace: *Workspace,
    by_state: bool,
    index: []u32,
    blocks: [32][]Pair = @splat(&.{}),
    len: u32 = 0,
    capacity: usize,
    work: Limits,

    fn deinit(self: *Search) void {
        var n: usize = self.blocks.len;
        while (n != 0) {
            n -= 1;
            if (self.blocks[n].len != 0) self.workspace.release(self.blocks[n]);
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

    fn representative(self: *Search, state: u32) Error!u32 {
        var i = state;
        while (i != 0) {
            const parent = self.index[i - 1];
            if (parent == none) break;
            try self.work.charge(1);
            if (parent != 0 and self.index[parent - 1] != none) {
                self.index[i - 1] = self.index[parent - 1];
            }
            i = parent;
        }
        return i;
    }

    fn enqueue(self: *Search, left: u32, right: u32, parent: u32, action: u16) Error!void {
        if (left == right) return;
        const lo = @min(left, right);
        const hi = @max(left, right);
        var next: u32 = none;
        if (self.by_state) {
            const a = try self.representative(lo);
            const b = try self.representative(hi);
            if (a == b) return;
            self.index[@max(a, b) - 1] = @min(a, b);
        } else {
            const key = (@as(u64, lo) << 32) | hi;
            const head = &self.index[@intCast(std.hash.int(key) % self.index.len)];
            next = head.*;
            var j = next;
            while (j != none) {
                try self.work.charge(1);
                const pair = self.get(j);
                if (pair.lo == lo and pair.hi == hi) return;
                j = pair.next;
            }
            head.* = self.len;
        }
        if (self.len >= self.capacity) return error.Exhausted;
        const slot = Slot.at(self.len);
        if (slot.offset == 0) {
            const count = @min(self.len + 1, self.capacity - self.len);
            self.blocks[slot.block] = try self.workspace.temporary(Pair, count);
        }
        self.blocks[slot.block][slot.offset] = .{
            .lo = lo,
            .hi = hi,
            .action = action,
            .parent = parent,
            .next = next,
        };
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
        const alloc = self.workspace.allocator();
        if (self.workspace.fixed != null) {
            alloc.free(self.index);
            self.index = &.{};
        }
        const actions = try alloc.alloc(u16, len);
        actions[len - 1] = last;
        i = index;
        while (self.get(i).parent != none) : (i = self.get(i).parent) {
            len -= 1;
            actions[len - 1] = self.get(i).action;
        }
        return actions;
    }
};

pub fn separate(
    alloc: Allocator,
    machine: d.Machine,
    left: u32,
    right: u32,
    limits: Limits,
) Error!?Witness {
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try findSeparator(&workspace, machine, left, right, limits);
    if (result) |*witness| workspace.finish(witness);
    return result;
}

fn findSeparator(
    workspace: *Workspace,
    machine: d.Machine,
    left: u32,
    right: u32,
    limits: Limits,
) Error!?Witness {
    const alloc = workspace.allocator();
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
    const count = @min(
        n - 1,
        limits.max_pairs,
        limits.max_frontier_bytes / (@sizeOf(Pair) + @sizeOf(u32)),
    );
    if (count == 0) return error.Exhausted;
    const bytes = limits.max_frontier_bytes - count * @sizeOf(u32);
    try work.charge(count);
    const index = try alloc.alloc(u32, count);
    @memset(index, none);
    var search = Search{
        .workspace = workspace,
        .by_state = count == n - 1,
        .index = index,
        .capacity = @min(limits.max_pairs, n - 1, bytes / @sizeOf(Pair)),
        .work = work,
    };
    defer alloc.free(search.index);
    defer search.deinit();
    try search.enqueue(left, right, none, 0);
    var i: u32 = 0;
    while (i < search.len) : (i += 1) {
        const pair = search.get(i);
        const xs = row(machine, pair.lo);
        const ys = row(machine, pair.hi);
        for (xs, ys, 0..) |x, y, a| {
            try search.work.charge(1);
            const differs = x.output != y.output or
                !std.meta.eql(machine.states[x.target], machine.states[y.target]);
            if (differs) {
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
