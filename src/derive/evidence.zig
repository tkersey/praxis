const std = @import("std");

pub const Error = error{
    DuplicateUse,
    MissingUse,
    NoncanonicalOrder,
    IncompatibleUse,
    Disagreement,
    InvalidLabel,
    InvalidFiberSize,
    AmbiguousSubstitution,
};

pub const Use = struct {
    candidate: u32,
    occurrence: u32,
    world: u32,
    composite: u32,
    support: u32,

    fn sameKey(a: Use, b: Use) bool {
        return a.candidate == b.candidate and a.occurrence == b.occurrence;
    }

    fn before(a: Use, b: Use) bool {
        return a.beforeKey(b.candidate, b.occurrence);
    }

    fn beforeKey(self: Use, candidate: u32, occurrence: u32) bool {
        if (self.candidate != candidate) return self.candidate < candidate;
        return self.occurrence < occurrence;
    }
};

pub const Substitution = struct { target: u32, source: u32 };

fn Row(comptime labels: usize) type {
    return struct {
        use: Use,
        outputs: [labels]u1,

        fn lessThan(_: void, lhs: @This(), rhs: @This()) bool {
            return lhs.use.before(rhs.use);
        }
    };
}

pub fn Transport(comptime n: usize, comptime middle: usize) type {
    return struct {
        const Self = @This();
        const Local = Row(middle);
        pub const Whole = [n * middle]u1;
        pub const Snapshot = [n]struct { use: Use, outputs: [middle]u8 };

        rows: [n]Local,

        fn validate(self: *const Self) Error!void {
            var previous: ?Use = null;
            for (&self.rows) |*row| {
                if (previous) |last| {
                    if (last.sameKey(row.use)) return error.DuplicateUse;
                    if (!last.before(row.use)) return error.NoncanonicalOrder;
                }
                previous = row.use;
            }
        }

        fn canonical(self: *Self) Error!void {
            std.mem.sortUnstable(Local, &self.rows, {}, Local.lessThan);
            try self.validate();
        }

        fn lowerBound(self: *const Self, candidate: u32, occurrence: u32) usize {
            if (n == 0) return 0;
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.rows[mid].use.beforeKey(candidate, occurrence)) lo = mid + 1 else hi = mid;
            }
            return lo;
        }

        fn find(self: *const Self, use: Use, seen: ?*[n]bool) Error!*const Local {
            const i = self.lowerBound(use.candidate, use.occurrence);
            if (n == 0 or i == n or !self.rows[i].use.sameKey(use)) return error.MissingUse;
            if (seen) |marked| {
                if (marked[i]) return error.DuplicateUse;
                marked[i] = true;
            }
            if (!std.meta.eql(self.rows[i].use, use)) return error.IncompatibleUse;
            return &self.rows[i];
        }

        fn match(self: *const Self, uses: *const [n]Use, output: ?*Whole) Error!void {
            try self.validate();
            var seen: [n]bool = @splat(false);
            for (uses, 0..) |use, i| {
                const row = try self.find(use, &seen);
                if (n * middle > 0) {
                    if (output) |whole| {
                        for (&row.outputs, 0..) |label, j| whole[j * n + i] = label;
                    }
                }
            }
        }

        pub fn abstract(uses: [n]Use, whole: Whole) Error!Self {
            var local: Self = undefined;
            for (&local.rows, uses, 0..) |*row, use, i| {
                row.use = use;
                if (n * middle > 0) {
                    for (&row.outputs, 0..) |*label, j| label.* = whole[j * n + i];
                }
            }
            try local.canonical();
            return local;
        }

        pub fn evaluate(self: Self, uses: [n]Use) Error!Whole {
            var whole: Whole = undefined;
            try self.match(&uses, &whole);
            return whole;
        }

        pub fn restrict(self: Self, comptime k: usize, uses: [k]Use) Error!Transport(k, middle) {
            try self.validate();
            var result: Transport(k, middle) = undefined;
            for (&result.rows, uses) |*row, use| row.* = (try self.find(use, null)).*;
            try result.canonical();
            return result;
        }

        pub fn glue(
            self: Self,
            comptime k: usize,
            other: Transport(k, middle),
            comptime total: usize,
        ) Error!Transport(total, middle) {
            try self.validate();
            try other.validate();
            var result: Transport(total, middle) = undefined;
            var used: usize = 0;
            for (&self.rows) |*row| {
                if (total == 0 or used == total) return error.InvalidFiberSize;
                result.rows[used] = row.*;
                used += 1;
            }
            for (&other.rows) |*row| {
                if (self.find(row.use, null)) |shared| {
                    if (!std.mem.eql(u1, &shared.outputs, &row.outputs)) return error.Disagreement;
                } else |err| switch (err) {
                    error.MissingUse => {
                        if (total == 0 or used == total) return error.InvalidFiberSize;
                        result.rows[used] = row.*;
                        used += 1;
                    },
                    else => return err,
                }
            }
            if (used != total) return error.InvalidFiberSize;
            try result.canonical();
            return result;
        }

        pub fn pullback(
            self: Self,
            comptime k: usize,
            map: []const Substitution,
        ) Error!Transport(k, middle) {
            try self.validate();
            var result: Transport(k, middle) = undefined;
            var used: usize = 0;
            var lowest: u32 = std.math.maxInt(u32);
            var highest: u32 = 0;
            for (map, 0..) |choice, i| {
                if (choice.target >= lowest and choice.target <= highest) {
                    for (map[0..i]) |earlier| {
                        if (earlier.target == choice.target) return error.AmbiguousSubstitution;
                    }
                }
                lowest = @min(lowest, choice.target);
                highest = @max(highest, choice.target);
                const start = self.lowerBound(choice.source, 0);
                for (self.rows[start..]) |*row| {
                    if (row.use.candidate != choice.source) break;
                    if (k == 0 or used == k) return error.InvalidFiberSize;
                    result.rows[used] = row.*;
                    result.rows[used].use.candidate = choice.target;
                    used += 1;
                }
            }
            if (used != k) return error.InvalidFiberSize;
            try result.canonical();
            return result;
        }

        pub fn freeze(self: Self) Error!Snapshot {
            try self.validate();
            var snapshot: Snapshot = undefined;
            for (&self.rows, &snapshot) |*row, *entry| {
                entry.use = row.use;
                for (&row.outputs, &entry.outputs) |label, *out| out.* = label;
            }
            return snapshot;
        }

        pub fn restore(uses: [n]Use, snapshot: Snapshot) Error!Self {
            var local: Self = undefined;
            for (&snapshot, &local.rows) |*entry, *row| {
                row.use = entry.use;
                for (&entry.outputs, &row.outputs) |label, *out| {
                    if (label > 1) return error.InvalidLabel;
                    out.* = @intCast(label);
                }
            }
            try local.match(&uses, null);
            return local;
        }
    };
}
