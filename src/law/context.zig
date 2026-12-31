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
                    const slot = letter * self.controls + control;
                    digits[slot] = self.digit(id, @intCast(letter), @intCast(control));
                }
            }
            hash.update(digits[0 .. 2 * self.controls]);
        }
        return hash.finalResult();
    }
};

const data = @import("praxis_data");

pub const local = blk: {
    const Op = data.context.calls.Op;
    const Value = union(enum) { unit, bit: bool, cell: u8 };
    const bits = [_]bool{ false, true };
    for (bits) |a| {
        for (bits) |b| {
            const slots = [_]Value{ .{ .bit = a }, .{ .bit = b }, .{ .cell = 1 } };
            var cells = [_]Value{ .{ .bit = !b }, .{ .bit = a } };
            if ((Op{ .literal = a }).local(&slots, &cells).?.bit != a or
                (Op{ .negate = 1 }).local(&slots, &cells).?.bit != !b or
                (Op{ .both = .{ 0, 1 } }).local(&slots, &cells).?.bit != (a and b) or
                (Op{ .xor_bits = .{ 0, 1 } }).local(&slots, &cells).?.bit != (a != b))
                @compileError("guest guard does not implement the Boolean rule");
            const old = (Op{ .read = 2 }).local(&slots, &cells).?;
            const result = (Op{ .write = .{ 2, 1 } }).local(&slots, &cells).?;
            if (old.bit != a or result != .unit or cells[0].bit == b or cells[1].bit != b or
                (Op{ .copy = 2 }).local(&slots, &cells).?.cell != 1)
                @compileError("guest storage does not preserve the selected location");
        }
    }
    break :blk Op.local;
};

pub const number = blk: {
    const Op = data.context.calls.Op;
    const up = (Op{ .increment = 3 }).number().?;
    const down = (Op{ .pred0 = 5 }).number().?;
    const zero = (Op{ .is_zero = 7 }).number().?;
    const parity = (Op{ .odd = 9 }).number().?;
    if (up.input != 3 or down.input != 5 or zero.input != 7 or parity.input != 9)
        @compileError("wrong natural operand");
    const facts = [_]?bool{ null, false, true };
    const shifts = [_]?data.context.calls.Change.Shift{ null, .decrease, .same };
    for (facts, shifts) |z, delta| {
        if (up.rule.change.shift(z) != .increase or down.rule.change.shift(z) != delta)
            @compileError("wrong natural displacement");
        for (facts) |p| {
            if (zero.testBit(z, p) != z or parity.testBit(z, p) != p)
                @compileError("wrong natural observation");
        }
    }
    break :blk Op.number;
};

pub const Order = data.context.Order;

pub const Support = struct {
    columns: usize,
    answers: []const ?u32,

    /// Checks the shape only. The caller must still establish that every
    /// row has a supported cell, either here or during decoder validation.
    pub fn validateDimensions(self: Support, limits: *data.DerivationLimits) !void {
        try limits.charge(1);
        if (self.columns == 0 or
            self.answers.len == 0 or
            self.answers.len % self.columns != 0)
        {
            return error.InvalidSupport;
        }
        const n = self.answers.len / self.columns;
        if (n > std.math.maxInt(u32) or
            n > limits.max_states or
            self.answers.len > limits.max_edges)
        {
            return error.Exhausted;
        }
    }

    pub fn validate(self: Support, limits: *data.DerivationLimits) !void {
        try self.validateDimensions(limits);
        const n = self.answers.len / self.columns;
        for (0..n) |row| {
            try limits.charge(self.columns);
            for (self.answers[row * self.columns ..][0..self.columns], 0..) |value, column| {
                try limits.pollScan(column);
                if (value != null) break;
            } else return error.InvalidSupport;
        }
    }
};

/// Two private bits. The source initially owns the lane choice. Each enabled
/// disclosure delivers only the other bit to the actor making the decision.
pub const Codec = struct {
    pub const Lane = enum { different, same, source, site, both };
    pub const Read = enum { absent, reliable, may_deny, try_first };

    lane: Lane = .different,
    public_lane: bool,
    read: Read = .reliable,
    read_cost: u16 = 1,
    delegate: bool = true,
    send: bool = true,
    delegate_cost: u16 = 2,

    pub fn required(self: Codec, f: u1, d: u1) u1 {
        return switch (self.lane) {
            .different => f ^ d,
            .same => ~(f ^ d),
            .source => f,
            .site => d,
            .both => f & d,
        };
    }
};

pub const Round = struct {
    worlds: u4 = 15,
    target: u4 = 8,
    disclosure: enum { sealed, early, late } = .sealed,
};
