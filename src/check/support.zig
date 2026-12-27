const std = @import("std");
const d = @import("praxis_data");
const Support = @import("law").context.Support;
const Limits = d.DerivationLimits;
const invalid = error.InvalidCertificate;

fn row(source: Support, x: usize) []const ?u32 {
    return source.answers[x * source.columns ..][0..source.columns];
}

fn checkDecoder(source: Support, table: d.context.SupportTable, touched: []u8, limits: *Limits) !void {
    const messages = table.answers.len / source.columns;
    for (touched, 0..) |*cell, i| {
        try limits.pollScan(i);
        cell.* = 0;
    }
    for (table.labels, 0..) |label, x| {
        if (label >= messages) return invalid;
        var supported = false;
        for (row(source, x), 0..) |answer, y| {
            try limits.charge(1);
            if (answer == null) continue;
            const index = @as(usize, label) * source.columns + y;
            if (table.answers[index] != answer) return invalid;
            touched[index] = 1;
            supported = true;
        }
        if (!supported) return invalid;
    }
    for (0..messages) |message| {
        var reachable = false;
        for (0..source.columns) |y| {
            try limits.charge(1);
            const index = message * source.columns + y;
            const present = table.answers[index] != null;
            if (present != (touched[index] != 0)) return invalid;
            reachable = reachable or present;
        }
        if (!reachable) return invalid;
    }
}

fn forced(source: Support, order: d.context.Order, left: usize, right: usize, limits: *Limits) !bool {
    var shared = false;
    for (row(source, left), row(source, right)) |a, b| {
        try limits.charge(1);
        if (a == null or b == null) continue;
        if (a != b) return false;
        shared = true;
    }
    return order == .payload or shared;
}

fn checkPath(source: Support, order: d.context.Order, witness: d.context.Witness, seen: []u8, limits: *Limits) !void {
    const path = witness.path;
    try limits.charge(seen.len);
    for (seen, 0..) |*cell, i| {
        try limits.pollScan(i);
        cell.* = 0;
    }
    for (path, 0..) |x, i| {
        try limits.charge(1);
        if (x >= seen.len or seen[x] != 0) return invalid;
        seen[x] = 1;
        if (i != 0 and !try forced(source, order, path[i - 1], x, limits)) return invalid;
    }
    const a = row(source, path[0])[witness.column] orelse return invalid;
    const b = row(source, path[path.len - 1])[witness.column] orelse return invalid;
    if (a == b) return invalid;
}

pub fn verify(alloc: std.mem.Allocator, source: Support, table: d.context.SupportTable, order: d.context.Order, result: d.context.SupportResult, limits: *Limits) !void {
    try limits.charge(1);
    const cells = table.answers.len;
    const cost = try source.checkCost(cells, if (result == .no_least) result.no_least.path.len else null);
    const rows = source.answers.len / source.columns;
    if (table.labels.len != rows or table.columns != source.columns) return invalid;
    if (result == .no_least and (result.no_least.rows != rows or result.no_least.column >= source.columns)) return invalid;
    const bytes = if (result == .least) cells else @max(rows, cells);
    if (bytes > limits.max_frontier_bytes or cost.pairs > limits.max_pairs or cost.work - 1 > limits.max_work)
        return error.Exhausted;
    try limits.charge(cells);
    {
        const scratch = try alloc.alloc(u8, bytes);
        defer alloc.free(scratch);
        try checkDecoder(source, table, scratch[0..table.answers.len], limits);
        switch (result) {
            // A checked single message already merges every pair.
            .least => if (cells > source.columns) for (table.labels, 0..) |label, x| {
                for (table.labels[0..x], 0..) |other, y| {
                    try limits.charge(1);
                    if (label != other and try forced(source, order, x, y, limits)) return invalid;
                }
            },
            .no_least => |witness| try checkPath(source, order, witness, scratch[0..rows], limits),
        }
    }
    try limits.charge(0);
}
