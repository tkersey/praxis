const std = @import("std");
const d = @import("praxis_data");
const Source = @import("law").context.Support;
const Limits = d.DerivationLimits;
const Allocator = std.mem.Allocator;
const Order = d.context.Order;
const unseen = std.math.maxInt(u32);

pub const Solution = struct {
    allocator: Allocator,
    table: d.context.SupportTable,
    order: Order,
    result: d.context.SupportResult,

    pub fn deinit(self: *Solution) void {
        if (self.result == .no_least) self.allocator.free(self.result.no_least.path);
        self.allocator.free(self.table.answers);
        self.allocator.free(self.table.labels);
        self.* = undefined;
    }
};

const Relation = union(enum) { disjoint, compatible, conflict: usize };

fn compare(source: Source, i: usize, j: usize, limits: *Limits) !Relation {
    const width = source.columns;
    try limits.charge(width);
    const left = source.answers[i * width ..][0..width];
    const right = source.answers[j * width ..][0..width];
    var relation: Relation = .disjoint;
    for (left, right, 0..) |a, b, column| {
        try limits.pollScan(column);
        if (a == null or b == null) continue;
        if (a != b) return .{ .conflict = column };
        relation = .compatible;
    }
    return relation;
}

const Partition = union(enum) {
    labels: usize,
    path: struct { len: usize, column: usize },
};

fn partition(
    alloc: Allocator,
    source: Source,
    order: Order,
    labels: []align(1) u32,
    limits: *Limits,
) !Partition {
    const n = labels.len;
    try limits.charge(0);
    const temp = try alloc.alignedAlloc(u32, .@"1", 2 * n);
    defer alloc.free(temp);
    const parent = temp[0..n];
    const queue = temp[n..];
    for (labels, 0..) |*label, i| {
        try limits.pollScan(i);
        label.* = unseen;
    }
    var count: u32 = 0;
    for (labels, 0..) |*start, root| {
        try limits.pollScan(root);
        if (start.* != unseen) continue;
        var len: usize = 1;
        queue[0] = @intCast(root);
        start.* = count;
        parent[root] = unseen;
        var pos: usize = 0;
        while (pos < len) : (pos += 1) {
            const x = queue[pos];
            for (labels, 0..) |*label, y| {
                try limits.pollScan(y);
                if (label.* != unseen) continue;
                const pair = try compare(source, x, y, limits);
                if (pair == .conflict or (pair == .disjoint and order == .joint)) continue;
                label.* = count;
                parent[y] = x;
                queue[len] = @intCast(y);
                len += 1;
            }
        }
        count += 1;
    }
    for (labels, 0..) |group, i| {
        try limits.charge(i);
        for (labels[0..i], 0..) |other, j| {
            try limits.pollScan(j);
            if (group != other) continue;
            const pair = try compare(source, i, j, limits);
            if (pair != .conflict) continue;
            try limits.charge(2 * @as(u64, n));
            var child: u32 = unseen;
            var node: u32 = @intCast(i);
            while (node != unseen) {
                try limits.charge(0);
                const up = parent[node];
                parent[node] = child;
                child = node;
                node = up;
            }
            node = @intCast(j);
            var len: usize = 0;
            while (node != unseen) : (node = parent[node]) {
                try limits.pollScan(len);
                labels[len] = node;
                len += 1;
            }
            return .{ .path = .{ .len = len, .column = pair.conflict } };
        }
    }
    return .{ .labels = count };
}

// After label initialization and the n full queue scans, either result must
// still pay for partitioning, writing both outputs and checking them.
fn minimumWork(n: u128, w: u128, pairs: u128, limits: *const Limits) u128 {
    // For m components every pair is visited, and the n-m tree edges are
    // revisited. Each additional message saves w but adds 3w in decoder
    // work alone. The minimum occurs at m = 1.
    const least = pairs * (w + 1) + (3 * n + 2) * w + 1;
    if (n < 3 or w < 2 or limits.max_proof_bytes < 3 * @sizeOf(u32) or
        (n - 1) * w > limits.max_frontier_bytes) return least;

    // An obstruction needs at least n+1 row comparisons. If the first
    // dequeue discovers everyone, the conflict must be between nonroots.
    // Otherwise the queue makes at least n comparisons before rechecking.
    // The earliest conflict scans one label and gives a three-row path.
    const obstruction = 6 * n * w + 4 * n + 8;
    return @min(least, obstruction);
}

pub const Proposal = struct {
    labels: []align(1) u32,
    cells: usize,
    choice: Partition,

    pub fn pathLen(self: Proposal) ?usize {
        return if (self.choice == .path) self.choice.path.len else null;
    }
};

pub fn propose(alloc: Allocator, source: Source, order: Order, limits: *Limits) !Proposal {
    const n = source.answers.len / source.columns;
    const pairs = @as(u64, n) * (n - 1) / 2;
    if (pairs > limits.max_pairs or n > limits.max_frontier_bytes / (2 * @sizeOf(u32)) or
        source.columns > limits.max_frontier_bytes) return error.Exhausted;
    try limits.charge(n);
    try limits.charge(@as(u64, n) * n);
    if (minimumWork(n, source.columns, pairs, limits) > limits.max_work) return error.Exhausted;
    const labels = try alloc.alignedAlloc(u32, .@"1", n);
    errdefer alloc.free(labels);
    const choice = try partition(alloc, source, order, labels, limits);
    const messages = if (choice == .labels) choice.labels else n - 1;
    const cells = messages * source.columns;
    if (choice == .path and choice.path.len > limits.max_proof_bytes / @sizeOf(u32)) {
        return error.Exhausted;
    }
    // Fund both outputs together before either allocation.
    try limits.charge(cells);
    if (choice == .path) try limits.charge(@as(u64, n) + choice.path.len);
    try limits.charge(source.answers.len);
    return .{ .labels = labels, .cells = cells, .choice = choice };
}

/// Takes ownership of the proposal on success. Only an obstruction replaces
/// the temporary path in labels. A least partition is already final.
pub fn emit(
    alloc: Allocator,
    source: Source,
    order: Order,
    proposal: Proposal,
    limits: *Limits,
) !Solution {
    const labels = proposal.labels;
    const n = labels.len;
    const cells = proposal.cells;
    const choice = proposal.choice;
    try limits.charge(0);
    const answers = try alloc.alignedAlloc(?u32, .@"1", cells);
    errdefer alloc.free(answers);
    var result: d.context.SupportResult = .least;
    errdefer if (result == .no_least) alloc.free(result.no_least.path);
    if (choice == .path) {
        const len = choice.path.len;
        try limits.charge(0);
        const path = try alloc.alignedAlloc(u32, .@"1", len);
        result = .{ .no_least = .{ .path = path, .column = choice.path.column, .rows = n } };
        for (path, 0..) |*row, i| {
            try limits.pollScan(i);
            row.* = labels[i];
        }
        const first = @min(path[0], path[1]);
        const last = @max(path[0], path[1]);
        for (labels, 0..) |*label, x| {
            try limits.pollScan(x);
            label.* = if (x == last) first else @intCast(x - @intFromBool(x > last));
        }
    }
    for (answers, 0..) |*answer, i| {
        try limits.pollScan(i);
        answer.* = null;
    }
    for (labels, 0..) |label, x| {
        const row = source.answers[x * source.columns ..][0..source.columns];
        for (row, 0..) |value, y| {
            try limits.pollScan(y);
            if (value != null) answers[label * source.columns + y] = value;
        }
    }
    return .{
        .allocator = alloc,
        .order = order,
        .table = .{ .columns = source.columns, .labels = labels, .answers = answers },
        .result = result,
    };
}
