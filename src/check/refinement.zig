const std = @import("std");
const d = @import("praxis_data");
const Pair = d.context.Pair;
const CheckWork = d.context.Refinement.CheckWork;
const invalid = error.InvalidCertificate;

/// Check the exact image both ways, then replay its canonical local ranks.
pub fn verify(
    alloc: std.mem.Allocator,
    source: []const Pair,
    table: d.context.Refinement,
    limits: *d.DerivationLimits,
) !void {
    return verifyWithin(alloc, source, table, limits, null);
}

pub fn verifyWithin(
    alloc: std.mem.Allocator,
    source: []const Pair,
    table: d.context.Refinement,
    limits: *d.DerivationLimits,
    prepared: ?CheckWork,
) !void {
    const image = table.image;
    if (image.len == 0 or image.len > source.len or image.len != table.joint_count) return invalid;
    if (source.len > limits.max_edges or image.len > limits.max_states or
        image.len > std.math.maxInt(u32) or image.len > limits.max_frontier_bytes)
    {
        return error.Exhausted;
    }

    const work = prepared orelse try d.context.Refinement.admitCheck(source, image, limits);
    try limits.charge(image.len);
    {
        const seen = try alloc.alloc(bool, image.len);
        defer alloc.free(seen);
        try checkImage(source, table, seen, work, limits);
    }
    try limits.charge(0);
}

fn checkImage(
    source: []const Pair,
    table: d.context.Refinement,
    seen: []bool,
    work: CheckWork,
    limits: *d.DerivationLimits,
) !void {
    const image = table.image;
    for (seen, 0..) |*entry, index| {
        try limits.pollScan(index);
        entry.* = false;
    }
    // Always check the retained image. When pricing already paid for the
    // lookups, replay must use exactly those probes.
    var prepaid = work.prepaid_probes;
    const available = if (prepaid) |*amount| amount else &limits.max_work;
    for (source) |pair| {
        try limits.charge(0);
        const i = try d.context.Refinement.find(image, pair, available);
        seen[i] = true;
    }
    if ((prepaid orelse 0) != 0) return invalid;
    var rows: usize = 0;
    var width: usize = 0;
    var i: usize = 0;
    while (i < image.len) {
        const old = image[i].old;
        if (i > 0 and image[i - 1].old >= old) return invalid;
        const start = i;
        while (i < image.len and image[i].old == old) : (i += 1) {
            try limits.charge(1);
            if (!seen[i] or (i > start and image[i - 1].target >= image[i].target)) return invalid;
        }
        rows += 1;
        width = @max(width, i - start);
        for (image[start..i], 0..) |entry, rank| {
            try limits.charge(work.replay);
            const label: ?u32 = if (i - start == 1) null else @intCast(rank);
            if ((table.save(old, entry.target) catch return invalid) != label) return invalid;
            if ((table.resolve(old, label) catch return invalid) != entry.target) return invalid;
        }
    }
    if (rows != table.old_count or width != table.alphabet) return invalid;
}
