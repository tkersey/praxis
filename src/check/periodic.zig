const std = @import("std");
const d = @import("praxis_data");
const c = d.context.periodic;
const Limits = d.DerivationLimits;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidCertificate;
const Rows = []const []const u32;

fn allocBytes(alloc: Allocator, len: usize) ![]u8 {
    try c.checkBacking(alloc, u8, len);
    return alloc.alloc(u8, len);
}

fn widths(source: c.Source, limits: *Limits) ![255]u8 {
    const sites = source.sites;
    if (sites.len > 255 or source.read.len > 255) return error.Exhausted;
    if (sites.len == 0 or sites[0].grant != null or source.read.len == 0)
        return error.InvalidSource;
    try limits.charge(sites.len);
    var bits: [255]u8 = undefined;
    var remaining: usize = 0;
    var i = sites.len;
    while (i != 0) {
        i -= 1;
        const site = sites[i];
        if ((site.width == 0) != (i == sites.len - 1)) return error.InvalidSource;
        remaining += site.width;
        const grant = site.grant orelse if (i == 0) source.initial else 0;
        if (remaining + grant > 30) return error.Exhausted;
        bits[i] = @intCast(remaining);
    }
    return bits;
}

fn debit(available: *usize, count: usize, size: usize) !void {
    if (count > available.* / size) return error.Exhausted;
    available.* -= count * size;
}

fn shape(source: c.Source, proof: c.Proof, limits: *Limits) !void {
    const bits = try widths(source, limits);
    if (proof.cells.len == 0 or proof.layers.len == 0) return invalid;
    if (proof.cells.len > c.none or proof.cells.len > limits.max_states) return error.Exhausted;
    var bytes = limits.max_proof_bytes;
    var pairs = limits.max_pairs;
    var edges = limits.max_edges;
    try debit(&bytes, proof.cells.len, @sizeOf(c.Cell));
    try debit(&bytes, proof.layers.len, @sizeOf(c.Layer));
    for (proof.layers) |layer| {
        try limits.charge(1);
        const s = layer.sort;
        if (s.site >= source.sites.len) return invalid;
        const width = @as(usize, bits[s.site]) + s.depth;
        if (width + s.remaining > 30) return invalid;
        if (layer.rows.len != @as(usize, 1) << @intCast(width)) return invalid;
        try debit(&pairs, layer.rows.len, 1);
        try debit(&bytes, layer.rows.len, @sizeOf([]const u32));
        for (layer.rows) |row| {
            try limits.charge(1);
            if (row.len < source.read.len) return invalid;
            try debit(&edges, row.len, 1);
            try debit(&bytes, row.len, @sizeOf(u32));
        }
    }
}

fn at(row: []const u32, n: usize, period: usize) u32 {
    if (n < row.len) return row[n];
    return row[row.len - period + (n - row.len) % period];
}

fn cleanup(source: c.Source, width: u8, raw: usize, n: usize) usize {
    var x = n;
    for (0..width) |j| {
        const flag = (raw >> @intCast(j)) & 1;
        x = switch (source.cleanup[flag]) {
            .keep => x,
            .up => x + 1,
            .pred => x -| 1,
            .reset => 0,
        };
    }
    return x;
}

const Replay = struct {
    source: c.Source,
    proof: c.Proof,
    limits: *Limits,
    used_layers: []bool,
    used_cells: []bool,

    fn require(self: Replay, sort: c.Sort) !Rows {
        var result: ?Rows = null;
        for (self.proof.layers, self.used_layers) |layer, *used| {
            try self.limits.charge(1);
            if (!std.meta.eql(layer.sort, sort)) continue;
            if (result != null) return invalid;
            used.* = true;
            result = layer.rows;
        }
        return result orelse invalid;
    }

    fn check(self: Replay, layer: c.Layer) !void {
        const s = layer.sort;
        const site = self.source.sites[s.site];
        const nested = s.depth != 0;
        const k = if (nested) 1 else site.width;
        const down = if (s.remaining > 0 and site.down) try self.require(.{
            .site = s.site,
            .remaining = s.remaining - 1,
            .depth = s.depth + 1,
        }) else null;
        const after = if (nested) try self.require(.{
            .site = s.site,
            .remaining = s.remaining,
            .depth = s.depth - 1,
        }) else if (k != 0) try self.require(.{
            .site = s.site + 1,
            .remaining = self.source.sites[s.site + 1].grant orelse s.remaining,
            .depth = 0,
        }) else null;
        const p = self.source.read.len;
        for (layer.rows, 0..) |row, raw| {
            const positive = if (down) |rows| rows[raw * 2] else &.{};
            const target = if (after) |rows| rows[raw >> @intCast(k)] else &.{};
            const longest = @max(row.len, positive.len, target.len);
            const bound = longest + @max(k, 1);
            for (0..bound) |n| {
                try self.limits.charge(1 + k);
                const id = at(row, n, p);
                if (id >= self.proof.cells.len) return invalid;
                self.used_cells[id] = true;
                const cell = self.proof.cells[id];
                if (!std.meta.eql(cell.sort, s) or cell.read != self.source.read[n % p] or
                    cell.up != at(row, n + 1, p)) return invalid;
                const call = if (down) |rows|
                    if (n == 0) rows[raw * 2 + 1][0] else at(positive, n - 1, p)
                else
                    c.none;
                if (cell.down != call) return invalid;
                if (after == null) {
                    if (cell.ret != c.none) return invalid;
                    continue;
                }
                const x = if (nested) n + (raw & 1) else cleanup(self.source, k, raw, n);
                if (cell.ret != at(target, x, p)) return invalid;
            }
        }
    }
};

fn fill(limits: *Limits, items: anytype, value: anytype) !void {
    for (items, 0..) |*item, i| {
        try limits.pollScan(i);
        item.* = value;
    }
}

fn replay(alloc: Allocator, source: c.Source, proof: c.Proof, limits: *Limits) !Rows {
    const count = proof.layers.len + proof.cells.len;
    if (count > limits.max_frontier_bytes) return error.Exhausted;
    try limits.charge(count);
    const memory = try allocBytes(alloc, count);
    defer alloc.free(memory);
    const used = std.mem.bytesAsSlice(bool, memory);
    try fill(limits, used, false);
    const r = Replay{
        .source = source,
        .proof = proof,
        .limits = limits,
        .used_layers = used[0..proof.layers.len],
        .used_cells = used[proof.layers.len..],
    };
    const root = try r.require(.{ .site = 0, .remaining = source.initial, .depth = 0 });
    for (proof.layers) |layer| try r.check(layer);
    for (used) |present| {
        try limits.charge(1);
        if (!present) return invalid;
    }
    return root;
}

const Reach = struct {
    ids: []align(1) u32,
    queue: []align(1) u32,
    count: usize = 0,

    fn add(self: *Reach, id: u32) u32 {
        if (id == c.none) return c.none;
        if (self.ids[id] == c.none) {
            self.ids[id] = @intCast(self.count);
            self.queue[self.count] = id;
            self.count += 1;
        }
        return self.ids[id];
    }
};

const Output = struct { entries: []u32, cells: []c.Cell };

fn traverse(
    alloc: Allocator,
    root: Rows,
    cells: []const c.Cell,
    limits: *Limits,
    output: ?Output,
) !usize {
    try limits.charge(cells.len);
    const scratch = try allocBytes(alloc, cells.len * 2 * @sizeOf(u32));
    defer alloc.free(scratch);
    const words = std.mem.bytesAsSlice(u32, scratch);
    var reach = Reach{ .ids = words[0..cells.len], .queue = words[cells.len..] };
    try fill(limits, reach.ids, c.none);
    for (root, 0..) |row, i| {
        try limits.charge(1);
        const entry = reach.add(row[0]);
        if (output) |out| out.entries[i] = entry;
    }
    var i: usize = 0;
    while (i < reach.count) : (i += 1) {
        try limits.charge(3);
        const cell = cells[reach.queue[i]];
        const up = reach.add(cell.up);
        const down = reach.add(cell.down);
        const ret = reach.add(cell.ret);
        if (output) |out| out.cells[i] = .{
            .sort = cell.sort,
            .read = cell.read,
            .up = up,
            .down = down,
            .ret = ret,
        };
    }
    return reach.count;
}

pub fn layout(storage: []u8, entries: usize, count: usize) !Output {
    var space = std.heap.FixedBufferAllocator.init(storage);
    const out = Output{
        .entries = try space.allocator().alloc(u32, entries),
        .cells = try space.allocator().alloc(c.Cell, count),
    };
    @memset(storage[0 .. @intFromPtr(out.entries.ptr) - @intFromPtr(storage.ptr)], 0);
    @memset(storage[space.end_index..], 0);
    return out;
}

fn issue(alloc: Allocator, root: Rows, cells: []const c.Cell, limits: *Limits) !c.Machine {
    var bytes = limits.max_frontier_bytes;
    try debit(&bytes, cells.len, 2 * @sizeOf(u32));
    const count = try traverse(alloc, root, cells, limits, null);
    const available = bytes;
    try debit(&bytes, @alignOf(u32) - 1, 1);
    try debit(&bytes, root.len, @sizeOf(u32));
    try debit(&bytes, count, @sizeOf(c.Cell));
    const storage = try allocBytes(alloc, available - bytes);
    errdefer alloc.free(storage);
    const out = try layout(storage, root.len, count);
    const reached = try traverse(alloc, root, cells, limits, out);
    std.debug.assert(reached == count);
    return .{ .storage = storage, .entries = out.entries, .cells = out.cells };
}

fn signature(cell: c.Cell, labels: []align(1) const u32) [4]u32 {
    const s = cell.sort;
    return .{
        @bitCast([4]u8{ s.site, s.remaining, s.depth, cell.read }),
        labels[cell.up],
        if (cell.down == c.none) c.none else labels[cell.down],
        if (cell.ret == c.none) c.none else labels[cell.ret],
    };
}

fn minimal(alloc: Allocator, cells: []const c.Cell, limits: *Limits) !void {
    const n = cells.len;
    var bytes = limits.max_frontier_bytes;
    try debit(&bytes, n, 4 * @sizeOf(u32));
    try limits.charge(n);
    const memory = try allocBytes(alloc, n * 4 * @sizeOf(u32));
    defer alloc.free(memory);
    const scratch = std.mem.bytesAsSlice(u32, memory);
    var old = scratch[0..n];
    var next = scratch[n .. 2 * n];
    const slots = scratch[2 * n ..];
    try fill(limits, old, 0);
    var groups: usize = 1;
    while (groups < n) {
        try limits.charge(slots.len);
        try fill(limits, slots, c.none);
        var count: usize = 0;
        for (cells, next, 0..) |cell, *out, i| {
            try limits.charge(1);
            const key = signature(cell, old);
            const hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
            var index: usize = @intCast(hash % slots.len);
            while (slots[index] != c.none) : (index = (index + 1) % slots.len) {
                try limits.charge(1);
                const j = slots[index];
                if (std.meta.eql(key, signature(cells[j], old))) {
                    out.* = next[j];
                    break;
                }
            } else {
                slots[index] = @intCast(i);
                out.* = @intCast(count);
                count += 1;
            }
        }
        if (count <= groups) return invalid;
        groups = count;
        std.mem.swap(@TypeOf(old), &old, &next);
    }
}

pub fn verify(
    alloc: Allocator,
    source: c.Source,
    proof: c.Proof,
    limits: *Limits,
) !c.Machine {
    try limits.charge(0);
    try shape(source, proof, limits);
    const root = try replay(alloc, source, proof, limits);
    try minimal(alloc, proof.cells, limits);
    var machine = try issue(alloc, root, proof.cells, limits);
    errdefer machine.deinit(alloc);
    try limits.charge(0);
    return machine;
}
