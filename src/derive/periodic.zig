const std = @import("std");
const data = @import("praxis_data");
const c = data.context.periodic;
const Limits = data.DerivationLimits;
const Workspace = @import("workspace.zig");
const Allocator = std.mem.Allocator;
const Row = []const u32;
const Rows = []const Row;
const bits_max = 30;

pub const Solution = struct {
    allocator: Allocator,
    proof: c.Proof,
    storage: ?[]u8 = null,

    pub fn deinit(self: *Solution) void {
        if (self.storage) |bytes| {
            self.allocator.free(bytes);
        } else {
            self.allocator.free(self.proof.cells);
            releaseLayers(self.allocator, self.proof.layers);
            self.allocator.free(self.proof.layers);
        }
        self.* = undefined;
    }
};

fn releaseLayers(alloc: Allocator, layers: []const c.Layer) void {
    var it = std.mem.reverseIterator(layers);
    while (it.next()) |layer| {
        const first = layer.rows[0];
        const last = layer.rows[layer.rows.len - 1];
        const count = (last.ptr - first.ptr) + last.len;
        alloc.free(first.ptr[0..count]);
        alloc.free(layer.rows);
    }
}

const Range = struct {
    bits: u8,
    lo: u8,
    hi: u8,

    fn depths(self: Range, down: bool, h: u8) u8 {
        return if (down) self.hi - h + 1 else 1;
    }

    fn count(self: Range, depth: u8) usize {
        std.debug.assert(self.bits + depth <= bits_max);
        return @as(usize, 1) << @intCast(self.bits + depth);
    }
};

const Shape = struct {
    ranges: [bits_max + 1]Range = undefined,
    layers: usize = 0,
    rows_max: usize = 0,
    length_max: usize = 0,
};

fn shapeOf(source: c.Source, limits: *Limits) !Shape {
    if (source.sites.len > 255 or source.read.len > 255) return error.Exhausted;
    if (source.sites.len == 0 or source.read.len == 0 or source.sites[0].grant != null)
        return error.InvalidSource;
    try limits.charge(source.sites.len);
    var width: usize = 0;
    for (source.sites, 1..) |site, end| {
        if ((site.width == 0) != (end == source.sites.len)) return error.InvalidSource;
        width += site.width;
    }
    var shape: Shape = .{ .length_max = source.read.len + width + source.initial };
    var rows: usize = 0;
    var lo = source.initial;
    var hi = source.initial;
    for (source.sites, 0..) |site, i| {
        if (site.grant) |grant| {
            lo = grant;
            hi = grant;
            shape.length_max += grant;
        }
        if (width + hi > bits_max) return error.Exhausted;
        if (site.down) lo = 0;
        const range: Range = .{ .bits = @intCast(width), .lo = lo, .hi = hi };
        shape.ranges[i] = range;
        for (lo..hi + 1) |h| {
            for (0..range.depths(site.down, @intCast(h))) |depth| {
                try limits.charge(1);
                const count = range.count(@intCast(depth));
                if (count > limits.max_pairs - rows) return error.Exhausted;
                rows += count;
                shape.rows_max = @max(shape.rows_max, count);
                shape.layers += 1;
            }
        }
        width -= site.width;
    }
    const minimum = @sizeOf(Row) + source.read.len * @sizeOf(u32);
    if (rows > limits.max_edges / source.read.len or rows > limits.max_proof_bytes / minimum or
        shape.layers > limits.max_states) return error.Exhausted;
    try limits.charge(rows);
    return shape;
}

fn at(row: Row, n: usize, p: usize) u32 {
    if (n < row.len) return row[n];
    return row[row.len - p + (n - row.len) % p];
}

const Exits = struct {
    down: Rows,
    ret: Rows,
    width: u8,
    ops: [2]c.Op,

    fn pull(self: Exits, raw: usize, p: usize, buf: []u32, limits: *Limits) !Row {
        if (self.ret.len == 0) return &.{};
        const lower = self.ret[raw >> @intCast(self.width)];
        var j: usize = self.width;
        try limits.charge(lower.len + j);
        var start = j;
        var len = lower.len;
        for (lower, 0..) |id, i| {
            try limits.pollScan(i);
            buf[start + i] = id;
        }
        while (j > 0) {
            j -= 1;
            const zero = buf[start];
            switch (self.ops[(raw >> @intCast(j)) & 1]) {
                .keep => {},
                .up => {
                    if (len == p) buf[start + len] = zero else len -= 1;
                    start += 1;
                },
                .pred => {
                    start -= 1;
                    buf[start] = zero;
                    if (len > p or zero != buf[start + p]) len += 1;
                },
                .reset => {
                    try limits.charge(p);
                    @memset(buf[start..][0..p], zero);
                    len = p;
                },
            }
        }
        return buf[start..][0..len];
    }

    fn zip(
        self: Exits,
        raw: usize,
        read: []const u8,
        buf: []u32,
        limits: *Limits,
    ) !Stream {
        const p = read.len;
        const ret = try self.pull(raw, p, buf, limits);
        var stream = Stream{ .read = read, .ret = ret, .len = @max(p, ret.len) };
        if (self.down.len != 0) {
            stream.zero = self.down[2 * raw + 1][0];
            stream.positive = self.down[2 * raw];
            const row = stream.positive;
            if (row.len > p or row[p - 1] != stream.zero)
                stream.len = @max(stream.len, row.len + 1);
        }
        return stream;
    }
};

const Head = struct { read: u8, down: u32, ret: u32 };

const Stream = struct {
    read: []const u8,
    ret: Row,
    zero: u32 = c.none,
    positive: Row = &.{},
    len: usize,

    fn head(self: Stream, n: usize) Head {
        const p = self.read.len;
        const zero = n == 0 or self.positive.len == 0;
        return .{
            .read = self.read[n % p],
            .down = if (zero) self.zero else at(self.positive, n - 1, p),
            .ret = if (self.ret.len == 0) c.none else at(self.ret, n, p),
        };
    }

    fn period(self: Stream, start: usize, limits: *Limits) !usize {
        const p = self.read.len;
        for (1..p) |k| {
            try limits.charge(1);
            if (p % k != 0) continue;
            for (k..p) |i| {
                try limits.charge(1);
                if (!std.meta.eql(self.head(start + i), self.head(start + i - k))) break;
            } else return k;
        }
        return p;
    }
};

fn reserve(available: *usize, comptime T: type, count: usize) !void {
    if (count > available.* / @sizeOf(T)) return error.Exhausted;
    available.* -= count * @sizeOf(T);
}

fn temporary(workspace: *Workspace, comptime T: type, count: usize) ![]T {
    if (workspace.fixed == null) try c.checkBacking(workspace.parent, T, count);
    return workspace.temporary(T, count);
}

const Node = struct {
    cell: c.Cell,
    next: u32,

    fn matches(self: Node, head: Head) bool {
        return self.cell.read == head.read and
            self.cell.down == head.down and self.cell.ret == head.ret;
    }
};

const Builder = struct {
    workspace: *Workspace,
    limits: *Limits,
    frontier: usize,
    proof: usize,
    edges: usize,
    blocks: [32][]Node = @splat(&.{}),
    count: u32 = 0,
    buckets: []u32,
    buffer: []u32,
    sort: c.Sort = undefined,

    fn release(self: *Builder) void {
        var it = std.mem.reverseIterator(&self.blocks);
        while (it.next()) |block| self.workspace.release(block);
    }

    fn get(self: *Builder, id: u32) *Node {
        std.debug.assert(id < self.count);
        const k = std.math.log2_int(u32, id + 1);
        const offset = id + 1 - (@as(u32, 1) << k);
        return &self.blocks[k][offset];
    }

    fn bucket(self: *Builder, head: Head) *u32 {
        const exits = @as(u64, head.down) << 32 | head.ret;
        const hash = std.hash.int(std.hash.int(exits) ^ head.read);
        return &self.buckets[@intCast(hash % self.buckets.len)];
    }

    fn append(self: *Builder, head: Head, up: u32) !u32 {
        const id = self.count;
        if (id == c.none or id >= self.limits.max_states) return error.Exhausted;
        try self.limits.charge(1);
        try reserve(&self.proof, c.Cell, 1);
        if (std.math.isPowerOfTwo(id + 1)) {
            const len = id + 1;
            try reserve(&self.frontier, Node, len);
            self.blocks[std.math.log2_int(u32, len)] = try temporary(self.workspace, Node, len);
        }
        self.count += 1;
        const first = self.bucket(head);
        self.get(id).* = .{
            .cell = .{
                .sort = self.sort,
                .read = head.read,
                .down = head.down,
                .ret = head.ret,
                .up = up,
            },
            .next = first.*,
        };
        first.* = id;
        return id;
    }

    fn cycle(self: *Builder, stream: Stream, start: usize) !u32 {
        const p = stream.read.len;
        try self.limits.charge(1);
        var id = self.bucket(stream.head(start)).*;
        while (id != c.none) : (id = self.get(id).next) {
            var cursor = id;
            for (start..stream.len) |n| {
                try self.limits.charge(1);
                const node = self.get(cursor);
                if (!node.matches(stream.head(n))) break;
                cursor = node.cell.up;
            } else if (cursor == id) return id;
        }
        const step = try stream.period(start, self.limits);
        const first = self.count;
        if (step > c.none - first) return error.Exhausted;
        std.debug.assert(p % step == 0);
        for (0..step) |i| {
            const up = if (i + 1 == step) first else self.count + 1;
            _ = try self.append(stream.head(start + i), up);
        }
        return first;
    }

    fn prefix(self: *Builder, head: Head, up: u32) !u32 {
        try self.limits.charge(1);
        var id = self.bucket(head).*;
        while (id != c.none) : (id = self.get(id).next) {
            try self.limits.charge(1);
            const node = self.get(id);
            if (node.cell.up == up and node.matches(head)) return id;
        }
        return self.append(head, up);
    }

    fn intern(self: *Builder, stream: Stream, ids: []u32) !void {
        const start = stream.len - stream.read.len;
        var id = try self.cycle(stream, start);
        try self.limits.charge(stream.read.len);
        for (ids[start..]) |*slot| {
            slot.* = id;
            id = self.get(id).cell.up;
        }
        std.debug.assert(id == ids[start]);
        var i = start;
        while (i > 0) {
            i -= 1;
            ids[i] = try self.prefix(stream.head(i), ids[i + 1]);
        }
    }

    fn layer(self: *Builder, exits: Exits, read: []const u8, count: usize) !c.Layer {
        const alloc = self.workspace.allocator();
        try reserve(&self.proof, Row, count);
        try self.limits.charge(count);
        var len: usize = 0;
        for (0..count) |raw| {
            try self.limits.pollScan(raw);
            const stream = try exits.zip(raw, read, self.buffer, self.limits);
            if (stream.len > self.edges) return error.Exhausted;
            self.edges -= stream.len;
            len += stream.len;
        }
        try reserve(&self.proof, u32, len);
        try c.checkBacking(alloc, Row, count);
        const rows = try alloc.alloc(Row, count);
        errdefer alloc.free(rows);
        try c.checkBacking(alloc, u32, len);
        const ids = try alloc.alloc(u32, len);
        errdefer alloc.free(ids);
        const buckets = self.buckets;
        defer self.buckets = buckets;
        self.buckets = buckets[0..@max(read.len, count)];
        try self.limits.charge(self.buckets.len);
        for (self.buckets, 0..) |*slot, i| {
            try self.limits.pollScan(i);
            slot.* = c.none;
        }
        var offset: usize = 0;
        for (rows, 0..) |*row, raw| {
            const stream = try exits.zip(raw, read, self.buffer, self.limits);
            const slice = ids[offset..][0..stream.len];
            try self.intern(stream, slice);
            row.* = slice;
            offset += stream.len;
        }
        std.debug.assert(offset == len);
        return .{ .sort = self.sort, .rows = rows };
    }

    fn collect(self: *Builder, source: c.Source, shape: *const Shape) !Solution {
        const alloc = self.workspace.allocator();
        try reserve(&self.proof, c.Layer, shape.layers);
        try c.checkBacking(alloc, c.Layer, shape.layers);
        const layers = try alloc.alloc(c.Layer, shape.layers);
        errdefer alloc.free(layers);
        var used: usize = 0;
        errdefer releaseLayers(alloc, layers[0..used]);
        var lower: [bits_max + 1]usize = undefined;
        var i = source.sites.len;
        while (i > 0) {
            i -= 1;
            const site = source.sites[i];
            const range = shape.ranges[i];
            var base: [bits_max + 1]usize = undefined;
            for (range.lo..range.hi + 1) |h| {
                base[h] = used;
                for (0..range.depths(site.down, @intCast(h))) |depth| {
                    self.sort = .{
                        .site = @intCast(i),
                        .remaining = @intCast(h),
                        .depth = @intCast(depth),
                    };
                    const down = site.down and h != 0;
                    const exits: Exits = .{
                        .down = if (down) layers[base[h - 1] + depth + 1].rows else &.{},
                        .ret = if (depth > 0)
                            layers[used - 1].rows
                        else if (site.width > 0)
                            layers[lower[source.sites[i + 1].grant orelse h]].rows
                        else
                            &.{},
                        .width = if (depth > 0) 1 else site.width,
                        .ops = if (depth > 0) .{ .keep, .up } else source.cleanup,
                    };
                    layers[used] = try self.layer(exits, source.read, range.count(@intCast(depth)));
                    used += 1;
                }
            }
            lower = base;
        }
        std.debug.assert(used == layers.len);
        try self.limits.charge(self.count);
        try c.checkBacking(alloc, c.Cell, self.count);
        const cells = try alloc.alloc(c.Cell, self.count);
        errdefer alloc.free(cells);
        for (cells, 0..) |*out, id| {
            try self.limits.pollScan(id);
            out.* = self.get(@intCast(id)).cell;
        }
        return .{ .allocator = alloc, .proof = .{ .layers = layers, .cells = cells } };
    }
};

fn stage(workspace: *Workspace, source: c.Source, limits: *Limits, shape: *const Shape) !Solution {
    var frontier = limits.max_frontier_bytes;
    const size = @max(source.read.len, shape.rows_max);
    try reserve(&frontier, u32, size);
    const len = shape.length_max + 2 * bits_max;
    try reserve(&frontier, u32, len);
    const buckets = try temporary(workspace, u32, size);
    defer workspace.release(buckets);
    const buffer = try temporary(workspace, u32, len);
    defer workspace.release(buffer);
    var builder: Builder = .{
        .workspace = workspace,
        .limits = limits,
        .frontier = frontier,
        .proof = limits.max_proof_bytes,
        .edges = limits.max_edges,
        .buckets = buckets,
        .buffer = buffer,
    };
    defer builder.release();
    return builder.collect(source, shape);
}

pub fn buildWithin(
    workspace: *Workspace,
    alloc: Allocator,
    source: c.Source,
    limits: *Limits,
) !Solution {
    const shape = try shapeOf(source, limits);
    workspace.* = try Workspace.initForScratch(alloc, u8, 0);
    errdefer workspace.deinit();
    return stage(workspace, source, limits, &shape);
}

pub fn build(alloc: Allocator, source: c.Source, limits: *Limits) !Solution {
    var workspace: Workspace = undefined;
    var result = try buildWithin(&workspace, alloc, source, limits);
    defer workspace.deinit();
    workspace.finish(&result);
    errdefer result.deinit();
    try limits.charge(0);
    return result;
}
