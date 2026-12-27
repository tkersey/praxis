const std = @import("std");
const d = @import("praxis_data");
const Product = @import("late.zig").Product;
const Workspace = @import("workspace.zig");
const Allocator = std.mem.Allocator;

pub const Result = struct {
    allocator: Allocator,
    machine: d.Machine,
    frontier_bytes: usize,
    storage: ?[]u8 = null,

    pub fn deinit(self: *Result) void {
        if (self.storage) |bytes| {
            self.allocator.free(bytes);
        } else {
            self.allocator.free(self.machine.edges);
            self.allocator.free(self.machine.states);
        }
        self.* = undefined;
    }
};

fn explore(product: *Product, online: d.Machine, next: []u32) !void {
    for (next, 0..) |*slot, i| {
        try product.limits.charge(0);
        slot.* = @intCast(i);
    }
    _ = try product.intern(std.mem.sliceAsBytes(next));
    var i: u32 = 0;
    while (i < product.len) : (i += 1) {
        const entry = product.at(i);
        const map = std.mem.bytesAsSlice(u32, entry.tuple);
        for (&entry.row.pushes, 0..) |*push, letter| {
            for (next, map) |*slot, state| {
                try product.limits.charge(1);
                slot.* = online.edges[@as(usize, state) * online.action_count + letter].target;
            }
            push.* = try product.intern(std.mem.sliceAsBytes(next));
        }
    }
}

fn emit(workspace: *Workspace, online: d.Machine, limits: *d.DerivationLimits) !Result {
    const n = online.states.len - 1;
    const actions: usize = online.action_count;
    const capacity = @min(std.math.maxInt(u32), limits.max_states, limits.max_edges / actions);
    if (capacity == 0 or n > limits.max_frontier_bytes / @sizeOf(u32)) return error.Exhausted;
    const width = n * @sizeOf(u32);
    const available = limits.max_frontier_bytes - width;
    const stride = @sizeOf(d.State) + actions * @sizeOf(d.Edge);
    const max_open = try Product.openCapacity(available, width, stride, capacity - 1);
    // Evaluation at the initial state covers all n online rows. Failed
    // prepend compatibility forces at least two maps over one such row.
    if (max_open <= n) return error.Exhausted;
    var product = try Product.init(workspace, limits, available, width, max_open);
    defer product.deinit();
    try limits.charge(n);
    const next = try workspace.temporary(u32, n);
    defer workspace.release(next);
    try explore(&product, online, next);

    const terminal = product.len;
    const count: usize = terminal + 1;
    if (count > product.available / stride) return error.Exhausted;
    try limits.charge(count * (actions + 1));
    const alloc = workspace.allocator();
    const states = try alloc.alloc(d.State, count);
    errdefer alloc.free(states);
    const edges = try alloc.alloc(d.Edge, count * actions);
    errdefer alloc.free(edges);
    for (states[0..terminal], 0..) |*state, i| {
        try limits.charge(0);
        const entry = product.at(@intCast(i));
        const endpoint = std.mem.bytesAsSlice(u32, entry.tuple)[0];
        const from = online.edges[endpoint * actions ..][0..actions];
        state.* = .{ .sort = 0, .view = 0 };
        const row = edges[i * actions ..][0..actions];
        for (row[0..2], entry.row.pushes) |*edge, target| edge.* = .{ .output = 0, .target = target };
        for (row[2..], from[2..]) |*edge, seal| edge.* = .{ .output = seal.output, .target = terminal };
    }
    states[terminal] = .{ .sort = 1, .view = 0 };
    @memset(edges[terminal * actions ..], .{ .output = 3, .target = terminal });
    try limits.charge(0);
    return .{
        .allocator = alloc,
        .machine = .{ .states = states, .edges = edges, .action_count = online.action_count },
        .frontier_bytes = limits.max_frontier_bytes - product.available + count * stride,
    };
}

pub fn build(alloc: Allocator, online: d.Machine, limits: *d.DerivationLimits) !Result {
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try emit(&workspace, online, limits);
    workspace.finish(&result);
    return result;
}
