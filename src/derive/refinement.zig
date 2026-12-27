const std = @import("std");
const d = @import("praxis_data");
const Pair = d.context.Pair;
const Workspace = @import("workspace.zig");

pub const Solution = struct {
    allocator: std.mem.Allocator,
    table: d.context.Refinement,
    storage: ?[]const u8 = null,

    pub fn deinit(self: *Solution) void {
        if (self.storage) |bytes| {
            self.allocator.free(bytes);
        } else {
            self.allocator.free(self.table.image);
        }
        self.* = undefined;
    }
};

fn before(a: Pair, b: Pair) bool {
    return if (a.old == b.old) a.target < b.target else a.old < b.old;
}

fn siftDown(heap: []Pair, start: usize) void {
    var root = start;
    while (root < heap.len / 2) {
        var child = root * 2 + 1;
        if (child + 1 < heap.len and before(heap[child], heap[child + 1])) child += 1;
        if (!before(heap[root], heap[child])) break;
        std.mem.swap(Pair, &heap[root], &heap[child]);
        root = child;
    }
}

fn sort(pairs: []Pair, limits: *d.DerivationLimits) !void {
    var start = pairs.len / 2;
    while (start > 0) {
        start -= 1;
        try limits.pollScan(start);
        siftDown(pairs, start);
    }
    var end = pairs.len;
    while (end > 1) {
        end -= 1;
        try limits.pollScan(end);
        std.mem.swap(Pair, &pairs[0], &pairs[end]);
        siftDown(pairs[0..end], 0);
    }
}

fn copy(dest: []align(1) Pair, source: []const Pair, limits: *d.DerivationLimits) !void {
    for (dest, source, 0..) |*out, pair, i| {
        try limits.pollScan(i);
        out.* = pair;
    }
}

const Prepared = struct {
    solution: Solution,
    work: d.context.Refinement.CheckWork,
};

pub fn build(
    alloc: std.mem.Allocator,
    source: []const Pair,
    limits: *d.DerivationLimits,
) !Prepared {
    if (source.len == 0) return error.EmptySupport;
    if (limits.max_states == 0 or
        source.len > limits.max_edges or
        source.len > std.math.maxInt(u32) or
        source.len > limits.max_frontier_bytes / @sizeOf(Pair))
    {
        return error.Exhausted;
    }
    // Reserve the copy and a worst-case heap build plus extraction before sorting.
    const depth: u64 = std.math.log2_int(usize, source.len);
    try limits.charge((4 * depth + 3) * source.len);
    // At least one pass, one retained pair, one probe per input and
    // eight units to initialize, visit and replay a singleton image.
    if (2 * @as(u64, source.len) + 9 > limits.max_work) return error.Exhausted;
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try collect(&workspace, source, limits);
    workspace.finish(&result.solution);
    errdefer result.solution.deinit();
    try limits.charge(0);
    return result;
}

fn collect(workspace: *Workspace, source: []const Pair, limits: *d.DerivationLimits) !Prepared {
    const sorted = try workspace.temporary(Pair, source.len);
    defer workspace.release(sorted);
    try copy(sorted, source, limits);
    try sort(sorted, limits);
    var count: usize = 0;
    var rows: usize = 0;
    var start: usize = 0;
    var alphabet: usize = 0;
    for (sorted) |pair| {
        try limits.charge(1);
        if (count == 0 or sorted[count - 1].old != pair.old) {
            rows += 1;
            start = count;
        } else if (sorted[count - 1].target == pair.target) continue;
        if (count == limits.max_states) return error.Exhausted;
        sorted[count] = pair;
        count += 1;
        alphabet = @max(alphabet, count - start);
    }
    try limits.charge(count);
    const work = try d.context.Refinement.admitCheck(source, sorted[0..count], limits);
    const image = try workspace.allocator().alignedAlloc(Pair, .@"1", count);
    errdefer workspace.allocator().free(image);
    try copy(image, sorted[0..count], limits);
    return .{
        .solution = .{
            .allocator = workspace.parent,
            .table = .{
                .image = image,
                .old_count = rows,
                .joint_count = count,
                .alphabet = alphabet,
            },
        },
        .work = work,
    };
}
