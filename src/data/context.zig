pub const Order = enum { payload, joint };

pub const SupportTable = struct {
    labels: []align(1) const u32,
    columns: usize,
    answers: []align(1) const ?u32,

    pub fn encode(self: SupportTable, row: usize) !u32 {
        if (row >= self.labels.len) return error.InvalidRow;
        return self.labels[row];
    }

    pub fn decode(self: SupportTable, message: u32, side: usize) !u32 {
        if (side >= self.columns) return error.InvalidColumn;
        if (message >= self.answers.len / self.columns) return error.InvalidMessage;
        return self.answers[@as(usize, message) * self.columns + side] orelse error.UnreachableInput;
    }
};

pub const Witness = struct {
    rows: usize,
    path: []align(1) const u32,
    column: usize,

    pub fn encode(self: Witness, step: usize, row: usize) !u32 {
        const std = @import("std");
        if (step >= self.path.len -| 1) return error.InvalidStep;
        if (row >= self.rows) return error.InvalidRow;
        const id = std.math.cast(u32, row) orelse return error.InvalidRow;
        return if (id == self.path[step + 1]) self.path[step] else id;
    }
};

pub const SupportResult = union(enum) { least, no_least: Witness };

/// Images of one reachable history under the old and requested observations.
pub const Pair = struct { old: u64, target: u64 };

/// Borrowed from a checked solution. Labels are local to an old observation.
pub const Refinement = struct {
    image: []align(1) const Pair,
    old_count: usize,
    joint_count: usize,
    alphabet: usize,

    const Limits = @import("root.zig").DerivationLimits;

    /// One logical probe per midpoint, including the matching entry.
    pub fn find(image: []align(1) const Pair, pair: Pair, available: *u64) !usize {
        var lo: usize = 0;
        var hi = image.len;
        while (lo < hi) {
            if (available.* == 0) return error.Exhausted;
            available.* -= 1;
            const i = lo + (hi - lo) / 2;
            const entry = image[i];
            if (entry.old == pair.old and entry.target == pair.target) return i;
            if (entry.old > pair.old or (entry.old == pair.old and entry.target > pair.target))
                hi = i
            else
                lo = i + 1;
        }
        return error.InvalidCertificate;
    }

    pub const CheckWork = struct {
        replay: u64,
        prepaid_probes: ?u64 = null,
    };

    /// The image fixes the cost of replay but the depth of a repeated
    /// lookup depends on which pair repeats. Price the actual searches
    /// only when the budget cannot cover every possible depth.
    pub fn admitCheck(source: []const Pair, image: []align(1) const Pair, limits: *Limits) !CheckWork {
        const std = @import("std");
        try limits.charge(0);
        const entries = image.len;
        if (entries == 0 or entries > source.len) return error.InvalidCertificate;
        if (entries > std.math.maxInt(u32)) return error.Exhausted;
        const depth: u64 = 1 + @as(u64, std.math.log2_int(usize, entries));
        const replay = 5 * depth + 1;
        // Every image entry must be found at least once. Midpoint search
        // fills each level except possibly the last. Only the extra
        // occurrences can vary from one probe to the full depth.
        const m: u64 = entries;
        const fixed = m * (2 + replay);
        const distinct = depth * (m + 1) + 1 - (@as(u64, 1) << @intCast(depth));
        const common = fixed + distinct;
        const extra = source.len - entries;
        if (common > limits.max_work or extra > limits.max_work - common) return error.Exhausted;
        if (extra > (limits.max_work - common) / depth) {
            // Debit probes as we go, even if a later allocation fails.
            // A missing pair ends the proof before any rank replay.
            const before = limits.max_work;
            for (source) |pair| {
                try limits.charge(0);
                _ = try find(image, pair, &limits.max_work);
            }
            if (limits.max_work < fixed) return error.Exhausted;
            return .{ .replay = replay, .prepaid_probes = before - limits.max_work };
        }
        return .{ .replay = replay };
    }

    fn bound(self: Refinement, old: u64, upper: bool) usize {
        var lo: usize = 0;
        var hi = self.image.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const key = self.image[mid].old;
            if (key < old or (upper and key == old)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn fiber(self: Refinement, old: u64) ![]align(1) const Pair {
        const start = self.bound(old, false);
        if (start == self.image.len or self.image[start].old != old) return error.UnreachableInput;
        return self.image[start..self.bound(old, true)];
    }

    pub fn width(self: Refinement, old: u64) !usize {
        return (try self.fiber(old)).len;
    }

    /// A withdrawn observation can be omitted exactly on singleton fibers.
    pub fn save(self: Refinement, old: u64, target: ?u64) !?u32 {
        const row = try self.fiber(old);
        const value = target orelse {
            if (row.len == 1) return null;
            return error.MissingSupport;
        };
        var lo: usize = 0;
        var hi = row.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (row[mid].target < value) lo = mid + 1 else hi = mid;
        }
        if (lo == row.len or row[lo].target != value) return error.UnreachableInput;
        if (row.len == 1) return null;
        return @intCast(lo);
    }

    pub fn resolve(self: Refinement, old: u64, label: ?u32) !u64 {
        const row = try self.fiber(old);
        if (row.len == 1) {
            if (label != null) return error.InvalidLabel;
            return row[0].target;
        }
        const index = label orelse return error.MissingSupport;
        if (index >= row.len) return error.InvalidLabel;
        return row[index].target;
    }
};
