const std = @import("std");

pub const Error = error{
    TooManyQuestions,
    IncompatiblePorts,
    InvalidCover,
    MissingSupport,
    UnreachableInput,
    EmptyDomain,
};

pub fn coversDemand(allowed: u64, demand: u64) bool {
    return demand & ~allowed == 0;
}

fn bit(index: usize) u64 {
    std.debug.assert(index < 64);
    return @as(u64, 1) << @intCast(index);
}

fn unionOf(demands: []const u64, selection: u64) u64 {
    var cases: u64 = 0;
    for (demands, 0..) |demand, i| {
        if (selection & bit(i) != 0) cases |= demand;
    }
    return cases;
}

pub fn answers(history: u64, demands: []const u64) Error!u64 {
    if (demands.len > 64) return error.TooManyQuestions;
    var result: u64 = 0;
    for (demands, 0..) |demand, i| {
        if (coversDemand(history, demand)) result |= bit(i);
    }
    return result;
}

const Port = struct {
    questions: [64]u64 = @splat(0),
    len: u8,

    fn copy(questions: []const u64) Error!Port {
        if (questions.len > 64) return error.TooManyQuestions;
        var port = Port{ .len = @intCast(questions.len) };
        @memcpy(port.questions[0..questions.len], questions);
        return port;
    }

    fn items(self: *const Port) []const u64 {
        return self.questions[0..self.len];
    }

    fn fitsWidth(self: *const Port, mask: u64) bool {
        return self.len == 64 or mask < bit(self.len);
    }
};

pub const Separation = struct {
    left: u64,
    right: u64,
    question: u6,
};

pub const Lift = struct {
    source: Port,
    target: Port,
    rows: [64]u64 = @splat(0),

    pub fn groups(self: *const Lift) []const u64 {
        return self.rows[0..@min(self.target.len, self.rows.len)];
    }

    pub fn support(self: *const Lift) u64 {
        var mask: u64 = 0;
        for (self.groups()) |row| mask |= row;
        return mask;
    }

    fn validate(self: *const Lift) Error!void {
        if (self.source.len > 64 or self.target.len > 64) return error.TooManyQuestions;
        for (self.groups(), self.target.items()) |row, demand| {
            if (!self.source.fitsWidth(row)) return error.InvalidCover;
            if (unionOf(self.source.items(), row) != demand) return error.InvalidCover;
        }
    }

    pub fn decode(self: *const Lift, observed: u64, available: u64) Error!u64 {
        try self.validate();
        const needed = self.support();
        if (!coversDemand(available, needed)) return error.MissingSupport;
        if (!self.source.fitsWidth(observed)) return error.UnreachableInput;
        const known = unionOf(self.source.items(), observed & needed);
        const possible = try answers(known, self.source.items());
        if ((possible ^ observed) & needed != 0) return error.UnreachableInput;
        return answers(observed, self.groups());
    }

    pub fn then(self: *const Lift, next: *const Lift) Error!Lift {
        try self.validate();
        try next.validate();
        if (!std.mem.eql(u64, self.target.items(), next.source.items())) {
            return error.IncompatiblePorts;
        }
        var composed = Lift{ .source = self.source, .target = next.target };
        for (next.groups(), 0..) |selection, y| {
            composed.rows[y] = unionOf(self.groups(), selection);
        }
        return composed;
    }

    pub fn select(self: *const Lift, rows: []const u64) Error!Lift {
        try self.validate();
        if (rows.len != self.target.len) return error.InvalidCover;
        var chosen = self.*;
        for (rows, 0..) |selection, y| {
            if (!coversDemand(self.rows[y], selection)) return error.InvalidCover;
            chosen.rows[y] = selection;
        }
        try chosen.validate();
        return chosen;
    }
};

pub const Construction = union(enum) {
    exact: Lift,
    impossible: Separation,
};

pub fn lift(source: []const u64, target: []const u64) Error!Construction {
    var result = Lift{ .source = try Port.copy(source), .target = try Port.copy(target) };
    for (target, 0..) |demand, y| {
        const row = try answers(demand, source);
        const covered = unionOf(source, row);
        if (covered != demand) return .{ .impossible = .{
            .left = demand,
            .right = covered,
            .question = @intCast(y),
        } };
        result.rows[y] = row;
    }
    return .{ .exact = result };
}

pub const Inventory = union(enum) {
    complete: []const u64,
    unknown,
};

pub fn Restricted(comptime capacity: u32) type {
    return union(enum) {
        exact: Table,
        impossible: Separation,
        unknown,
        exhausted,

        const Row = struct {
            input: u64,
            output: u64,

            fn before(_: void, a: Row, b: Row) bool {
                return a.input < b.input;
            }

            fn compare(input: u64, row: Row) std.math.Order {
                return std.math.order(input, row.input);
            }
        };
        pub const Table = struct {
            entries: [capacity]Row = undefined,
            count: u32 = 0,

            pub fn decode(self: *const Table, observed: u64) Error!u64 {
                const i = std.sort.binarySearch(Row, self.entries[0..self.count], observed, Row.compare) orelse
                    return error.UnreachableInput;
                return self.entries[i].output;
            }
        };

        pub fn derive(
            source: []const u64,
            target: []const u64,
            inventory: Inventory,
        ) Error!@This() {
            if (source.len > 64 or target.len > 64) return error.TooManyQuestions;
            const histories = switch (inventory) {
                .unknown => return .unknown,
                .complete => |cases| cases,
            };
            if (histories.len == 0) return error.EmptyDomain;
            if (capacity == 0) return .exhausted;
            var children: [capacity][2]u32 = undefined;
            var root: u32 = capacity;
            var table: Table = .{};
            scan: for (histories) |history| {
                const input = try answers(history, source);
                var link = &root;
                var bits = input;
                while (link.* != capacity) : (bits >>= 1) {
                    const entry = table.entries[link.*];
                    if (entry.input == input) {
                        const first = entry.output;
                        const difference = try answers(first, target) ^ try answers(history, target);
                        if (difference == 0) continue :scan;
                        return .{ .impossible = .{
                            .left = first,
                            .right = history,
                            .question = @intCast(@ctz(difference)),
                        } };
                    }
                    link = &children[link.*][@as(u1, @truncate(bits))];
                }
                if (table.count == capacity) return .exhausted;
                link.* = table.count;
                children[table.count] = @splat(capacity);
                table.entries[table.count] = .{ .input = input, .output = history };
                table.count += 1;
            }
            const entries = table.entries[0..table.count];
            for (entries) |*entry| entry.output = try answers(entry.output, target);
            std.mem.sortUnstable(Row, entries, {}, Row.before);
            return .{ .exact = table };
        }
    };
}

pub fn Menus(comptime contexts: u32) type {
    return struct {
        rows: [contexts]u64 = undefined,
        row_of: [contexts]u32 = undefined,
        count: u32 = 0,

        pub fn compile(histories: [contexts]u64, policies: []const u64) Error!@This() {
            if (contexts == 0) return error.EmptyDomain;
            var result: @This() = .{};
            for (histories, 0..) |history, context| {
                const menu = try answers(history, policies);
                const used = result.rows[0..result.count];
                const index = std.mem.findScalar(u64, used, menu) orelse i: {
                    result.rows[result.count] = menu;
                    result.count += 1;
                    break :i used.len;
                };
                result.row_of[context] = @intCast(index);
            }
            return result;
        }

        pub fn uniform(self: *const @This()) u64 {
            std.debug.assert(self.count != 0);
            var result = self.rows[0];
            for (self.rows[1..self.count]) |row| result &= row;
            return result;
        }
    };
}
