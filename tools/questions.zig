const std = @import("std");
const Run = @import("detached.zig");

fn take(bytes: *[]const u8, n: usize) ![]const u8 {
    if (bytes.len < n) return error.TruncatedRecord;
    const prefix = bytes.*[0..n];
    bytes.* = bytes.*[n..];
    return prefix;
}

fn image(bytes: *[]const u8, width: usize) ![]const u8 {
    if (bytes.len == 0 or bytes.*[0] == 0) return error.MissingImage;
    return take(bytes, 1 + 64 + width + bytes.*[0]);
}

const Batch = struct {
    records: []const u8,
    images: std.Io.Writer,
    expected: std.Io.Writer,

    fn init(r: *Run, records: []const u8, capacity: usize) !Batch {
        return .{
            .records = records,
            .images = .fixed(try r.arena.alloc(u8, records.len)),
            .expected = .fixed(try r.arena.alloc(u8, capacity)),
        };
    }

    fn add(b: *Batch, table: []const u8) !void {
        try b.images.writeAll(try image(&b.records, table.len));
        try b.expected.writeAll(table);
    }

    fn verify(b: *Batch, r: *Run, argv: []const []const u8, width: usize) !void {
        if (b.records.len != 0) return error.ExtraRecord;
        const images = b.images.buffered();
        var rest: []const u8 = images;
        const first = try image(&rest, width);
        const wrong = try r.arena.dupe(u8, try image(&rest, width));
        @memcpy(wrong[1..][0 .. 64 + width], first[1..][0 .. 64 + width]);
        try r.reject(argv, wrong, "WrongPlan");
        const actual = try r.run(argv, images);
        if (!std.mem.eql(u8, b.expected.buffered(), actual)) return error.WrongDecoder;
    }
};

fn answers(code: usize, comptime width: usize, history: usize) u8 {
    var result: u8 = 0;
    inline for (0..width) |i| {
        const demand = code / (comptime std.math.pow(usize, 8, i)) % 8;
        for ([_]usize{ 1, 2, 4 }) |atom| {
            if (demand & atom != 0 and history & atom == 0) break;
        } else result |= 1 << i;
    }
    return result;
}

fn inspect(batch: *Batch, old: usize, new: usize, restricted: bool, full: []const u8) !bool {
    var table: [8]u8 = @splat(255);
    var conflict = false;
    for (full, 0..) |observed, history| {
        const allowed = !restricted or switch (history) {
            0, 3, 4, 7 => true,
            else => false,
        };
        const before = answers(old, 3, history);
        const after = answers(new, 2, history);
        const expected: u8 = if (allowed) before | (after << 3) else 255;
        if (observed != expected) return error.WrongControl;
        if (!allowed) continue;
        if (table[before] != 255 and table[before] != after) conflict = true;
        table[before] = after;
    }
    if (!conflict) {
        try batch.add(&table);
        return true;
    }
    const tag, const a, const b, const question = (try take(&batch.records, 4))[0..4].*;
    if (tag != 0 or a >= 8 or b >= 8 or question >= 2) return error.BadWitness;
    if (full[a] == 255 or full[b] == 255) return error.OutsideDomain;
    const delta = full[a] ^ full[b];
    if (delta & 7 != 0 or delta & (@as(u8, 8) << @intCast(question)) == 0)
        return error.NotSeparated;
    return false;
}

pub fn compare(r: *Run) ![]const u8 {
    if (r.args.len != 3) return error.ExpectedIssuerControlConsumer;
    const issue, const control, const recover = r.args[0..3].*;
    const full = try r.run(&.{control}, "");
    if (full.len != 2 * 512 * 64 * 8) return error.WrongControlLength;
    var batch = try Batch.init(r, try r.run(&.{issue}, ""), 29182 * 8);
    var rows = full;
    for ([_]bool{ false, true }) |restricted| {
        var exact: usize = 0;
        for (0..512) |old| for (0..64) |new| {
            if (try inspect(&batch, old, new, restricted, try take(&rows, 8))) exact += 1;
        };
        if (exact != @as(usize, if (restricted) 20891 else 8291)) return error.WrongDomainCount;
    }
    try batch.verify(r, &.{recover}, 8);
    try chains(r, issue, recover, full);
    return "Checked 3,196 chains and every support withdrawal, " ++
        "including 204 chains with different support requirements.\n" ++
        "Verified 29,182 detached decoders and 36,354 separating witnesses on two domains.\n";
}

fn worlds(full: []const u8, from: usize, to: usize) []const u8 {
    return full[8 * (64 * expand(from) + expand(to)) ..][0..4];
}

fn expand(code: usize) usize {
    return code % 4 + 8 * (code / 4 % 4) + 64 * (code / 16);
}

fn cover(rows: []const u8, available: u8) ?[2]u8 {
    var groups: [2]u8 = @splat(available);
    for (&groups, [_]u8{ 8, 16 }) |*group, bit| {
        for (rows) |row| {
            if (row & bit != 0) group.* &= row;
        }
        for (rows) |row| {
            if (row & bit == 0 and row & group.* == group.*) return null;
        }
    }
    return groups;
}

fn chains(r: *Run, issue: []const u8, recover: []const u8, full: []const u8) !void {
    var batch = try Batch.init(r, try r.run(&.{ issue, "--chains" }, ""), 3196 * 2 * 64);
    var count: usize = 0;
    var distinct: usize = 0;
    var disrupted: usize = 0;
    for (0..64) |j| for (0..16) |k| {
        const first = cover(worlds(full, j, k), 7) orelse continue;
        for (0..16) |l| {
            const second = cover(worlds(full, k, l), 3) orelse continue;
            var staged: [2]u8 = @splat(0);
            for (second, &staged) |via, *group| {
                if (via & 1 != 0) group.* |= first[0];
                if (via & 2 != 0) group.* |= first[1];
            }
            const rows = worlds(full, j, l);
            const direct = cover(rows, 7) orelse return error.MissingComposition;
            count += 1;
            if (!std.mem.eql(u8, &staged, &direct)) distinct += 1;
            if ((staged[0] | staged[1]) != (direct[0] | direct[1])) disrupted += 1;
            for ([_][2]u8{ staged, direct }) |route| {
                if (!std.mem.eql(u8, try take(&batch.records, 2), &route))
                    return error.WrongSupport;
                const needed = route[0] | route[1];
                var table: [64]u8 = @splat(255);
                for (rows) |row| for (0..8) |mask| {
                    const expected = if (mask & needed == needed) row >> 3 else 4;
                    const slot = &table[8 * (row & mask) + mask];
                    if (slot.* != 255 and slot.* != expected) return error.ConflictingAnswers;
                    slot.* = expected;
                };
                try batch.add(&table);
            }
        }
    };
    if (count != 3196 or distinct != 588 or disrupted != 204) return error.WrongChainCounts;
    try batch.verify(r, &.{ recover, "--chains" }, 64);
}
