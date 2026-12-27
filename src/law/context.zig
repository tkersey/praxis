const std = @import("std");
const Generator = @import("root.zig").Generator(2);

pub const Late = struct {
    tables: []const u8,
    controls: u8 = 2,
    generator: Generator = .{ .body = .{ .previous, .{ .consume = .{ 0, 1 } } } },

    pub fn validate(self: Late) !void {
        try self.generator.validate();
        const body = self.generator.body;
        if (body[0] != .previous or !std.mem.eql(u8, &body[1].consume, &.{ 0, 1 }))
            return error.UnsupportedGenerator;
        if (self.tables.len == 0 or self.tables.len > 256) return error.InvalidFamily;
        switch (self.controls) {
            1 => for (self.tables) |id| {
                if (id > 3) return error.InvalidTable;
            },
            2 => {},
            else => return error.InvalidFamily,
        }
    }

    pub fn digit(self: Late, id: u8, letter: u1, control: u8) u8 {
        const position = self.controls * letter + control;
        return (id >> @intCast(self.controls * position)) & (2 * self.controls - 1);
    }

    pub fn binding(self: Late) ![32]u8 {
        return self.bind("Praxis/LateMatch/1");
    }

    pub fn joinBinding(self: Late) ![32]u8 {
        return self.bind("Praxis/LateJoin/1");
    }

    fn bind(self: Late, comptime domain: []const u8) ![32]u8 {
        try self.validate();
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(domain ++ "\x00");
        hash.update(&.{ 2, 2, 0, 0, 0, self.controls });
        var count: [4]u8 = undefined;
        std.mem.writeInt(u32, &count, @intCast(self.tables.len), .little);
        hash.update(&count);
        for (self.tables) |id| {
            var digits: [4]u8 = undefined;
            for (0..2) |letter| {
                for (0..self.controls) |control| {
                    digits[letter * self.controls + control] = self.digit(id, @intCast(letter), @intCast(control));
                }
            }
            hash.update(digits[0 .. 2 * self.controls]);
        }
        return hash.finalResult();
    }
};

const data = @import("praxis_data");
pub const Order = data.context.Order;

pub const Support = struct {
    columns: usize,
    answers: []const ?u32,

    pub fn validate(self: Support, limits: *data.DerivationLimits) !void {
        try limits.charge(1);
        if (self.columns == 0 or self.answers.len == 0 or self.answers.len % self.columns != 0) return error.InvalidSupport;
        const n = self.answers.len / self.columns;
        if (n > std.math.maxInt(u32) or n > limits.max_states or self.answers.len > limits.max_edges) return error.Exhausted;
        for (0..n) |row| {
            try limits.charge(self.columns);
            for (self.answers[row * self.columns ..][0..self.columns], 0..) |value, column| {
                try limits.pollScan(column);
                if (value != null) break;
            } else return error.InvalidSupport;
        }
    }

    /// Lower bounds for a successful check. The checker still debits actual
    /// work, including the prefix needed to find each unequal answer.
    pub fn checkCost(self: Support, cells: usize, path_len: ?usize) !struct { pairs: u128, work: u128 } {
        const w = self.columns;
        if (w == 0 or self.answers.len % w != 0 or cells == 0 or cells > self.answers.len or cells % w != 0)
            return error.InvalidCertificate;
        const n: u128 = self.answers.len / w;
        const messages: u128 = cells / w;
        const decoder = 1 + @as(u128, self.answers.len) + 2 * @as(u128, cells);
        if (path_len) |len| {
            if (len < 3 or len > n or messages == 1) return error.InvalidCertificate;
            // Each path edge scans all columns. The endpoints conflict in
            // one specified column and form one additional pair.
            return .{ .pairs = len, .work = decoder + n + len + (len - 1) * w };
        }
        if (messages == 1) return .{ .pairs = 0, .work = decoder };
        // Each message occurs. Unequal pairs are fewest when all but one
        // message have a single row. Each such pair probes at least once.
        const pairs = n * (n - 1) / 2;
        const unequal = (messages - 1) * (2 * n - messages) / 2;
        return .{ .pairs = pairs, .work = decoder + pairs + unequal };
    }
};
