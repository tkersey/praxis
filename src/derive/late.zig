const std = @import("std");
const d = @import("praxis_data");
const law = @import("law");
const quotient = @import("quotient.zig");
const Workspace = @import("workspace.zig");
const Allocator = std.mem.Allocator;
const Source = law.context.Late;
const none = std.math.maxInt(u32);

const Row = struct {
    next: u32,
    pushes: [2]u32,
};

const Block = struct {
    rows: []Row = &.{},
    tuples: []u8 = &.{},
};

pub const Product = struct {
    scratch: *Workspace,
    limits: *d.DerivationLimits,
    available: usize,
    max_open: usize,
    width: usize,
    heads: []u32,
    blocks: [32]Block = @splat(.{}),
    len: u32 = 0,

    /// Discovery keeps whole blocks (1, 2, 4, ...) while emitting the
    /// graph. Only live rows and a terminal need space in the graph.
    fn openCapacity(remaining: usize, width: usize, output_stride: usize, ceiling: usize) usize {
        const stride = @sizeOf(Row) + width;
        var slots: usize = 1;
        var best: usize = 0;
        // A block slot costs at least sizeof(Row), so doubling the
        // number that fits cannot overflow usize.
        while (slots <= remaining / stride) : (slots = 2 * slots + 1) {
            const rows = (remaining - slots * stride) / output_stride;
            const open = rows -| 1;
            best = @max(best, @min(slots, open));
            if (best >= ceiling or open <= slots) break;
        }
        return @min(best, ceiling);
    }

    pub fn init(
        scratch: *Workspace,
        limits: *d.DerivationLimits,
        available: usize,
        width: usize,
        actions: usize,
        minimum_open: usize,
    ) !Product {
        const capacity = @min(none, limits.max_states, limits.max_edges / actions);
        if (capacity <= minimum_open or width > available / (4 * @sizeOf(u32))) {
            return error.Exhausted;
        }
        const buckets = width * 4;
        const remaining = available - buckets * @sizeOf(u32);
        const stride = @sizeOf(d.State) + actions * @sizeOf(d.Edge);
        const max_open = openCapacity(remaining, width, stride, capacity - 1);
        if (max_open < minimum_open) return error.Exhausted;
        try limits.charge(buckets);
        const heads = try scratch.temporary(u32, buckets);
        @memset(heads, none);
        return .{
            .scratch = scratch,
            .limits = limits,
            .available = remaining,
            .max_open = max_open,
            .width = width,
            .heads = heads,
        };
    }

    pub fn deinit(self: *Product) void {
        var it = std.mem.reverseIterator(&self.blocks);
        while (it.next()) |block| {
            self.scratch.release(block.tuples);
            self.scratch.release(block.rows);
        }
        self.scratch.release(self.heads);
    }

    const Entry = struct { row: *Row, tuple: []u8 };

    pub fn at(self: *Product, i: u32) Entry {
        const k = std.math.log2_int(u32, i + 1);
        const offset = i + 1 - (@as(u32, 1) << k);
        const block = self.blocks[k];
        return .{
            .row = &block.rows[offset],
            .tuple = block.tuples[offset * self.width ..][0..self.width],
        };
    }

    pub fn intern(self: *Product, tuple: []const u8) !u32 {
        try self.limits.charge(self.width);
        const bucket = std.hash.Wyhash.hash(0, tuple) % self.heads.len;
        const head = &self.heads[@intCast(bucket)];
        var i = head.*;
        while (i != none) {
            const entry = self.at(i);
            try self.limits.charge(self.width);
            if (std.mem.eql(u8, entry.tuple, tuple)) return i;
            i = entry.row.next;
        }
        const id = self.len;
        if (id >= self.max_open) return error.Exhausted;
        try self.limits.charge(self.width);
        if (std.math.isPowerOfTwo(id + 1)) {
            const count: usize = id + 1;
            const stride = @sizeOf(Row) + self.width;
            if (count > self.available / stride) return error.Exhausted;
            self.available -= count * stride;
            const block = &self.blocks[std.math.log2_int(u32, id + 1)];
            block.rows = try self.scratch.temporary(Row, count);
            block.tuples = try self.scratch.temporary(u8, count * self.width);
        }
        const entry = self.at(id);
        @memcpy(entry.tuple, tuple);
        entry.row.next = head.*;
        head.* = id;
        self.len += 1;
        return id;
    }

    fn explore(self: *Product, source: Source) !void {
        var scratch: [256]u8 = undefined;
        const next = scratch[0..self.width];
        try self.limits.charge(self.width);
        @memset(next, 0);
        _ = try self.intern(next);
        const m: u16 = source.controls;
        var i: u32 = 0;
        while (i < self.len) : (i += 1) {
            const entry = self.at(i);
            for (&entry.row.pushes, 0..) |*target, symbol| {
                try self.limits.charge(self.width);
                for (source.tables, entry.tuple, next) |id, state, *out| {
                    if (state == 2 * m) {
                        out.* = state;
                    } else {
                        const digit = source.digit(id, @intCast(symbol), state % source.controls);
                        out.* = @intCast(@min(2 * m, m * (state / m) + digit));
                    }
                }
                target.* = try self.intern(next);
            }
        }
    }
};

fn discover(
    workspace: *Workspace,
    source: Source,
    limits: *d.DerivationLimits,
    frontier: *usize,
) !d.Machine {
    const width = source.tables.len;
    const actions = width + 2;
    var scratch = Workspace{ .parent = workspace.allocator() };
    defer if (workspace.fixed) |*fixed| fixed.reset();
    var product = try Product.init(&scratch, limits, limits.max_frontier_bytes, width, actions, 1);
    defer product.deinit();
    try product.explore(source);

    const count: usize = product.len + 1;
    const stride = @sizeOf(d.State) + actions * @sizeOf(d.Edge);
    if (count > product.available / stride) return error.Exhausted;
    frontier.* = limits.max_frontier_bytes - product.available + count * stride;
    try limits.charge(count * (actions + 1));
    const states = try workspace.temporary(d.State, count);
    errdefer workspace.release(states);
    const edges = try workspace.temporary(d.Edge, count * actions);
    errdefer workspace.release(edges);
    const terminal = product.len;
    for (states[0..terminal], 0..) |*state, i| {
        try limits.charge(0);
        const entry = product.at(@intCast(i));
        state.* = .{ .sort = 0, .view = 0 };
        const row = edges[i * actions ..][0..actions];
        for (row[0..2], entry.row.pushes) |*edge, target| {
            edge.* = .{ .output = 0, .target = target };
        }
        for (row[2..], entry.tuple) |*edge, s| {
            edge.* = .{ .output = if (s == 2 * source.controls) 2 else 1, .target = terminal };
        }
    }
    states[terminal] = .{ .sort = 1, .view = 0 };
    @memset(edges[terminal * actions ..], .{ .output = 3, .target = terminal });
    return .{ .states = states, .edges = edges, .action_count = @intCast(actions) };
}

pub fn lower(
    alloc: Allocator,
    source: Source,
    limits: *d.DerivationLimits,
    peak: *usize,
    comptime join: bool,
) !quotient.Result {
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = blk: {
        const raw = try discover(&workspace, source, limits, peak);
        defer workspace.release(raw.states);
        defer workspace.release(raw.edges);
        const reduced = try quotient.minimizeFor(
            workspace.allocator(),
            raw,
            limits,
            if (join) .intermediate else .staged_input,
        );
        peak.* = @max(peak.*, reduced.frontier_bytes);
        break :blk reduced;
    };
    workspace.finish(&result);
    return result;
}
