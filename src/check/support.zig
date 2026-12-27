const std = @import("std");
const d = @import("praxis_data");
const Support = @import("law").context.Support;
const Limits = d.DerivationLimits;
const invalid = error.InvalidCertificate;

fn row(source: Support, x: usize) []const ?u32 {
    return source.answers[x * source.columns ..][0..source.columns];
}

fn checkRows(
    source: Support,
    table: d.context.SupportTable,
    touched: ?[]u8,
    limits: *Limits,
) !void {
    const messages = table.answers.len / source.columns;
    // Every message must be reached. With one per row no other row
    // can supply an answer at a missing column, even after relabeling.
    const bijective = messages == table.labels.len;
    for (table.labels, 0..) |label, x| {
        if (label >= messages) return invalid;
        var supported = false;
        var extra = false;
        try limits.charge(source.columns);
        for (row(source, x), 0..) |answer, y| {
            try limits.pollScan(y);
            const index = @as(usize, label) * source.columns + y;
            if (answer == null) {
                if (bijective and table.answers[index] != null) extra = true;
                continue;
            }
            if (table.answers[index] != answer) return invalid;
            if (touched) |marks| marks[index] = 1;
            supported = true;
        }
        if (!supported) return error.InvalidSupport;
        if (extra) return invalid;
    }
}

fn checkDecoder(
    source: Support,
    table: d.context.SupportTable,
    touched: []u8,
    limits: *Limits,
) !void {
    const messages = table.answers.len / source.columns;
    for (touched, 0..) |*cell, i| {
        try limits.pollScan(i);
        cell.* = 0;
    }
    try checkRows(source, table, touched, limits);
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

fn forced(
    source: Support,
    order: d.context.Order,
    left: usize,
    right: usize,
    limits: *Limits,
) !bool {
    var shared = false;
    for (row(source, left), row(source, right)) |a, b| {
        try limits.charge(1);
        if (a == null or b == null) continue;
        if (a != b) return false;
        shared = true;
    }
    return order == .payload or shared;
}

fn checkPath(
    source: Support,
    order: d.context.Order,
    witness: d.context.Witness,
    seen: []u8,
    limits: *Limits,
) !void {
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

fn checkLeast(
    source: Support,
    labels: []align(1) const u32,
    messages: usize,
    order: d.context.Order,
    limits: *Limits,
) !void {
    for (labels, 0..) |label, x| {
        if (label >= messages) return invalid;
        for (labels[0..x], 0..) |other, y| {
            try limits.charge(1);
            if (label != other and try forced(source, order, x, y, limits)) return invalid;
        }
    }
    try limits.charge(0);
}

const Pending = enum { none, pairs };

// Every pair costs one unit. Only different labels need column probes.
fn pairWork(
    rows: usize,
    messages: usize,
    width: usize,
    pairs: u128,
) struct { min: u128, max: u128 } {
    // Each message needs a row. Concentrating all extra rows in one
    // group maximizes equal-label pairs. The first column may suffice.
    const largest: u128 = rows - messages + 1;
    const most_same = largest * (largest - 1) / 2;
    // Moving a row to a group smaller by two or more reduces equal
    // pairs. Balanced groups may need every column for every other pair.
    const q: u128 = rows / messages;
    const extra = rows % messages;
    const fewest_same = messages * q * (q - 1) / 2 + extra * q;
    return .{
        .min = pairs + (pairs - most_same),
        .max = pairs + (pairs - fewest_same) * width,
    };
}

fn fund(
    source: Support,
    labels: []align(1) const u32,
    cells: usize,
    order: d.context.Order,
    path_len: ?usize,
    limits: *Limits,
    comptime supplied: bool,
) !Pending {
    try limits.charge(1);
    const w = source.columns;
    if (w == 0 or source.answers.len % w != 0 or cells == 0 or
        cells > source.answers.len or cells % w != 0)
    {
        return invalid;
    }
    const rows = source.answers.len / w;
    if (labels.len != rows) return invalid;
    if (cells > limits.max_frontier_bytes) return error.Exhausted;
    const decoder = @as(u128, source.answers.len) + 2 * @as(u128, cells);
    var pending: Pending = .none;
    if (path_len) |len| {
        if (len < 3 or len > rows or cells == w) return invalid;
        // Each edge scans all columns. The endpoint conflict adds one pair.
        if (len > limits.max_pairs or rows > limits.max_frontier_bytes or
            decoder + rows + len + (len - 1) * w > limits.max_work) return error.Exhausted;
    } else if (cells > w) {
        const pairs = @as(u128, rows) * (rows - 1) / 2;
        const work = pairWork(rows, cells / w, w, pairs);
        if (pairs > limits.max_pairs or decoder + work.min > limits.max_work) {
            return error.Exhausted;
        }
        // Check a supplied decoder first if every possible column probe
        // fits. Otherwise price the actual proof before any allocation.
        if (supplied and decoder + work.max <= limits.max_work) {
            pending = .pairs;
        } else {
            try checkLeast(source, labels, cells / w, order, limits);
        }
    }
    // For one message, decoder validity alone proves leastness.
    if (decoder > limits.max_work) return error.Exhausted;
    try limits.charge(cells);
    return pending;
}

/// The compiler only has labels at this point. Finish the variable-cost
/// proof before it allocates and emits the decoder.
pub fn prepare(
    source: Support,
    labels: []align(1) const u32,
    cells: usize,
    order: d.context.Order,
    path_len: ?usize,
    limits: *Limits,
) !void {
    const pending = try fund(source, labels, cells, order, path_len, limits, false);
    std.debug.assert(pending == .none);
}

fn checkDimensions(
    source: Support,
    table: d.context.SupportTable,
    result: d.context.SupportResult,
) !void {
    const rows = table.labels.len;
    if (source.columns == 0 or
        table.columns != source.columns or
        rows != source.answers.len / source.columns)
    {
        return invalid;
    }
    const cells = table.answers.len;
    if (cells == 0 or cells > source.answers.len or cells % source.columns != 0) return invalid;
    if (result == .no_least) {
        const w = result.no_least;
        if (w.rows != rows or
            w.column >= source.columns or
            w.path.len < 3 or
            w.path.len > rows)
        {
            return invalid;
        }
    }
}

pub fn finish(
    alloc: std.mem.Allocator,
    source: Support,
    table: d.context.SupportTable,
    order: d.context.Order,
    result: d.context.SupportResult,
    limits: *Limits,
) !void {
    // Compiler output first becomes available after the partition proof.
    try checkDimensions(source, table, result);
    const rows = table.labels.len;
    const cells = table.answers.len;
    const bytes = if (result == .least) cells else @max(rows, cells);
    {
        try limits.charge(0);
        const scratch = try alloc.alloc(u8, bytes);
        defer alloc.free(scratch);
        try checkDecoder(source, table, scratch[0..cells], limits);
        if (result == .no_least) {
            try checkPath(source, order, result.no_least, scratch[0..rows], limits);
        }
    }
    try limits.charge(0);
}

pub fn verify(
    alloc: std.mem.Allocator,
    source: Support,
    table: d.context.SupportTable,
    order: d.context.Order,
    result: d.context.SupportResult,
    limits: *Limits,
) !void {
    // Use the source validation pass to check every supplied assignment.
    // Only after this can it be worth proving the partition is least.
    try checkDimensions(source, table, result);
    try checkRows(source, table, null, limits);
    const len = if (result == .no_least) result.no_least.path.len else null;
    const pending = try fund(source, table.labels, table.answers.len, order, len, limits, true);
    try finish(alloc, source, table, order, result, limits);
    if (pending == .pairs) {
        try checkLeast(
            source,
            table.labels,
            table.answers.len / source.columns,
            order,
            limits,
        );
    }
}
