const std = @import("std");
const d = @import("praxis_data");
const Limits = d.DerivationLimits;
const invalid = error.InvalidCertificate;
const unseen = std.math.maxInt(u32);

pub fn frontierBytes(chunks: d.Machine) u64 {
    return @as(u64, chunks.states.len -| 1) *| (5 * @sizeOf(u32));
}

fn row(machine: d.Machine, state: usize) []const d.Edge {
    return machine.edges[state * machine.action_count ..][0..machine.action_count];
}

fn formation(machine: d.Machine, limits: *Limits) !void {
    if (machine.states.len < 2 or machine.states.len > unseen) return invalid;
    if (machine.action_count < 3 or machine.action_count > 258) return invalid;
    if (machine.edges.len != @as(u64, machine.states.len) * machine.action_count) return invalid;
    if (machine.states.len > limits.max_states or machine.edges.len > limits.max_edges) {
        return error.Exhausted;
    }
    const terminal = machine.states.len - 1;
    for (machine.states, 0..) |state, i| {
        try limits.charge(1 + machine.action_count);
        if (state.view != 0 or state.sort != @intFromBool(i == terminal)) return invalid;
        for (row(machine, i), 0..) |edge, action| {
            if (i == terminal) {
                if (edge.output != 3 or edge.target != terminal) return invalid;
            } else if (action < 2) {
                if (edge.output != 0 or edge.target >= terminal) return invalid;
            } else if (edge.target != terminal or (edge.output != 1 and edge.output != 2)) {
                return invalid;
            }
        }
    }
}

fn project(
    online: d.Machine,
    chunks: d.Machine,
    incoming: u32,
    image: []align(1) u32,
    queue: []align(1) u32,
    limits: *Limits,
) !void {
    try limits.charge(image.len);
    @memset(image, unseen);
    image[0] = incoming;
    queue[0] = 0;
    var count: usize = 1;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        try limits.charge(4);
        const chunk = queue[i];
        const actions = row(chunks, chunk);
        const expected = row(online, image[chunk]);
        if (incoming == 0) {
            try limits.charge(actions.len - 2);
            for (actions[2..], expected[2..]) |seal, answer| {
                if (seal.output != answer.output) return invalid;
            }
        }
        for (actions[0..2], expected[0..2]) |push, step| {
            const to = push.target;
            if (image[to] == unseen) {
                image[to] = step.target;
                queue[count] = to;
                count += 1;
            } else if (image[to] != step.target) return invalid;
        }
    }
    if (count != image.len) return invalid;
}

fn refine(
    prior: []align(1) const u32,
    image: []align(1) const u32,
    next: []align(1) u32,
    slots: []align(1) u32,
    limits: *Limits,
) !usize {
    try limits.charge(slots.len);
    @memset(slots, unseen);
    var count: usize = 0;
    for (prior, image, next, 0..) |label, result, *out, i| {
        try limits.charge(1);
        const pair = (@as(u64, label) << 32) | result;
        var slot: usize = @intCast(std.hash.int(pair) % slots.len);
        while (slots[slot] != unseen) : (slot = (slot + 1) % slots.len) {
            try limits.charge(1);
            const j = slots[slot];
            if (prior[j] == label and image[j] == result) {
                out.* = next[j];
                break;
            }
        } else {
            slots[slot] = @intCast(i);
            out.* = @intCast(count);
            count += 1;
        }
    }
    return count;
}

pub fn verify(
    alloc: std.mem.Allocator,
    online: d.Machine,
    chunks: d.Machine,
    limits: *Limits,
) !void {
    try limits.charge(0);
    if (online.action_count != chunks.action_count) return invalid;
    try formation(online, limits);
    try formation(chunks, limits);
    const bytes = frontierBytes(chunks);
    if (bytes > limits.max_frontier_bytes) return error.Exhausted;
    const n = chunks.states.len - 1;
    try limits.charge(n);
    const scratch = try alloc.alloc(u8, @intCast(bytes));
    defer alloc.free(scratch);
    const words = std.mem.bytesAsSlice(u32, scratch);
    const image = words[0..n];
    var prior = words[n .. 2 * n];
    var next = words[2 * n .. 3 * n];
    const slots = words[3 * n ..];
    @memset(prior, 0);
    var distinct: usize = 1;
    for (0..online.states.len - 1) |incoming| {
        try project(online, chunks, @intCast(incoming), image, slots[0..n], limits);
        if (distinct == n) continue;
        distinct = try refine(prior, image, next, slots, limits);
        std.mem.swap(@TypeOf(prior), &prior, &next);
    }
    if (distinct != n) return invalid;
    try limits.charge(0);
}

pub fn compatible(alloc: std.mem.Allocator, online: d.Machine, limits: *Limits) !bool {
    try formation(online, limits);
    const n = online.states.len - 1;
    // Each projection starts by initializing a complete image.
    if (n > limits.max_work or n > limits.max_frontier_bytes / (2 * @sizeOf(u32))) {
        return error.Exhausted;
    }
    try limits.charge(0);
    const scratch = try alloc.alloc(u8, n * 2 * @sizeOf(u32));
    defer alloc.free(scratch);
    const words = std.mem.bytesAsSlice(u32, scratch);
    for (online.edges[0..2]) |letter| {
        project(
            online,
            online,
            letter.target,
            words[0..n],
            words[n..],
            limits,
        ) catch |err| switch (err) {
            error.InvalidCertificate => return false,
            else => return err,
        };
    }
    return true;
}
