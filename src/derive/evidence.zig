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
        if (a.candidate != b.candidate) return a.candidate < b.candidate;
        return a.occurrence < b.occurrence;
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

        fn validate(self: Self) Error!void {
            var previous: ?Use = null;
            for (self.rows) |row| {
                if (previous) |last| {
                    if (last.sameKey(row.use)) return error.DuplicateUse;
                    if (!last.before(row.use)) return error.NoncanonicalOrder;
                }
                previous = row.use;
            }
        }

        fn canonical(rows: [n]Local) Error!Self {
            var local: Self = .{ .rows = rows };
            std.mem.sortUnstable(Local, &local.rows, {}, Local.lessThan);
            try local.validate();
            return local;
        }

        fn find(self: Self, use: Use) Error!Local {
            for (self.rows) |row| {
                if (!use.sameKey(row.use)) continue;
                if (!std.meta.eql(row.use, use)) return error.IncompatibleUse;
                return row;
            }
            return error.MissingUse;
        }

        pub fn abstract(uses: [n]Use, whole: Whole) Error!Self {
            var rows: [n]Local = undefined;
            for (&rows, uses, 0..) |*row, use, i| {
                row.use = use;
                if (n * middle > 0) {
                    for (&row.outputs, 0..) |*label, j| label.* = whole[j * n + i];
                }
            }
            return canonical(rows);
        }

        pub fn evaluate(self: Self, uses: [n]Use) Error!Whole {
            try self.validate();
            var whole: Whole = undefined;
            for (uses, 0..) |use, i| {
                for (uses[0..i]) |earlier| {
                    if (use.sameKey(earlier)) return error.DuplicateUse;
                }
                const row = try self.find(use);
                if (n * middle > 0) {
                    for (row.outputs, 0..) |label, j| whole[j * n + i] = label;
                }
            }
            return whole;
        }

        pub fn restrict(self: Self, comptime k: usize, uses: [k]Use) Error!Transport(k, middle) {
            try self.validate();
            var rows: [k]Local = undefined;
            for (&rows, uses) |*row, use| row.* = try self.find(use);
            return Transport(k, middle).canonical(rows);
        }

        pub fn glue(
            self: Self,
            comptime k: usize,
            other: Transport(k, middle),
            comptime total: usize,
        ) Error!Transport(total, middle) {
            try self.validate();
            try other.validate();
            var rows: [total]Local = undefined;
            var used: usize = 0;
            for (self.rows) |row| {
                if (total == 0 or used == total) return error.InvalidFiberSize;
                rows[used] = row;
                used += 1;
            }
            for (other.rows) |row| {
                if (self.find(row.use)) |shared| {
                    if (!std.meta.eql(shared.outputs, row.outputs)) return error.Disagreement;
                } else |err| switch (err) {
                    error.MissingUse => {
                        if (total == 0 or used == total) return error.InvalidFiberSize;
                        rows[used] = row;
                        used += 1;
                    },
                    else => return err,
                }
            }
            if (used != total) return error.InvalidFiberSize;
            return Transport(total, middle).canonical(rows);
        }

        pub fn pullback(
            self: Self,
            comptime k: usize,
            map: []const Substitution,
        ) Error!Transport(k, middle) {
            try self.validate();
            var rows: [k]Local = undefined;
            var used: usize = 0;
            for (map, 0..) |choice, i| {
                for (map[0..i]) |earlier| {
                    if (earlier.target == choice.target) return error.AmbiguousSubstitution;
                }
                for (self.rows) |row| {
                    if (row.use.candidate != choice.source) continue;
                    if (k == 0 or used == k) return error.InvalidFiberSize;
                    rows[used] = row;
                    rows[used].use.candidate = choice.target;
                    used += 1;
                }
            }
            if (used != k) return error.InvalidFiberSize;
            return Transport(k, middle).canonical(rows);
        }

        pub fn freeze(self: Self) Error!Snapshot {
            try self.validate();
            var snapshot: Snapshot = undefined;
            for (self.rows, &snapshot) |row, *entry| {
                entry.use = row.use;
                for (row.outputs, &entry.outputs) |label, *out| out.* = label;
            }
            return snapshot;
        }

        pub fn restore(uses: [n]Use, snapshot: Snapshot) Error!Self {
            var local: Self = undefined;
            for (snapshot, &local.rows) |entry, *row| {
                row.use = entry.use;
                for (entry.outputs, &row.outputs) |label, *out| {
                    if (label > 1) return error.InvalidLabel;
                    out.* = @intCast(label);
                }
            }
            _ = try local.evaluate(uses);
            return local;
        }
    };
}
