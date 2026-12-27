const std = @import("std");
const law = @import("law");
pub const Term = law.Term;
pub const Op = law.Op;
pub const Profile = law.Profile;
pub const Promise = law.Promise;
pub const Slot = enum { first, second };
pub const Converter = struct {
    values: [2]u1,
    pub fn id(self: Converter) u2 {
        return @as(u2, self.values[0]) << 1 | self.values[1];
    }
};
pub const Status = union(enum) {
    missing_both,
    missing_first: u4,
    missing_second: u4,
    waiting,
    returned: u1,
};
pub const Error = law.Error || error{
    Duplicate,
    Blocked,
    Incomplete,
    Conflict,
    InvalidRecord,
    NoSpace,
};
pub const record_size = law.max_ops + 9;
pub const Residual = struct {
    term: Term,
    allowed: u4,
    first: ?u2 = null,
    second: ?u2 = null,
    reply: ?u1 = null,

    pub fn enter(term: Term, allowed: u4) Error!Residual {
        try term.validate();
        return .{ .term = term, .allowed = allowed };
    }

    pub fn status(self: *const Residual) Error!Status {
        const port = try law.derive(self.term);
        const x = self.first orelse {
            if (self.reply != null) return error.Incomplete;
            if (self.second) |y| {
                return .{ .missing_first = @intCast(port.bindSecond(y, self.allowed)) };
            }
            return .missing_both;
        };
        const y = self.second orelse {
            if (self.reply != null) return error.Incomplete;
            return .{ .missing_second = @intCast(port.bindFirst(x, self.allowed)) };
        };
        if (!port.fits(x, y, self.allowed)) return error.Blocked;
        if (self.reply) |r| return .{ .returned = try self.term.evaluate(x, y, r) };
        return .waiting;
    }

    pub fn bind(self: Residual, slot: Slot, component: Converter) Error!Residual {
        var out = self;
        const field = switch (slot) {
            .first => &out.first,
            .second => &out.second,
        };
        if (field.* != null) return error.Duplicate;
        field.* = component.id();
        _ = try out.status();
        return out;
    }

    pub fn respond(self: Residual, r: u1) Error!Residual {
        if (self.reply) |prior| if (prior != r) return error.Conflict;
        var out = self;
        out.reply = r;
        _ = try out.status();
        return out;
    }

    pub fn freeze(self: *const Residual, buffer: []u8) Error![]const u8 {
        _ = try self.status();
        const end = 9 + self.term.len;
        if (buffer.len < end) return error.NoSpace;
        @memcpy(buffer[0..4], "PXB1");
        buffer[4] = self.allowed;
        buffer[5] = if (self.first) |x| x else 4;
        buffer[6] = if (self.second) |y| y else 4;
        buffer[7] = if (self.reply) |r| r else 2;
        buffer[8] = self.term.len;
        for (self.term.code[0..self.term.len], 9..) |op, i| buffer[i] = @backingInt(op);
        return buffer[0..end];
    }

    pub fn restore(bytes: []const u8) Error!Residual {
        if (bytes.len < 9 or
            !std.mem.eql(u8, bytes[0..4], "PXB1") or
            bytes[4] > 15 or
            bytes[5] > 4 or
            bytes[6] > 4 or
            bytes[7] > 2 or
            bytes[8] > law.max_ops or
            bytes.len != 9 + bytes[8])
        {
            return error.InvalidRecord;
        }
        var term = Term{ .len = bytes[8] };
        for (bytes[9..], 0..) |tag, i| {
            if (tag < 1 or tag > @backingInt(Op.either)) return error.InvalidRecord;
            term.code[i] = @fromBackingInt(@intCast(tag));
        }
        const out = Residual{
            .term = term,
            .allowed = @intCast(bytes[4]),
            .first = if (bytes[5] == 4) null else @intCast(bytes[5]),
            .second = if (bytes[6] == 4) null else @intCast(bytes[6]),
            .reply = if (bytes[7] == 2) null else @intCast(bytes[7]),
        };
        _ = try out.status();
        return out;
    }
};
pub const Generator = law.Generator;
pub const Scope = law.Scope;
