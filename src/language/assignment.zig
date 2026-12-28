const law = @import("law");
const Assignment = @This();

imports: [2]?u2 = .{ null, null },
reply: ?u1 = null,

pub const Status = union(enum) {
    missing_both,
    missing_first: u4,
    missing_second: u4,
    waiting,
    returned: u1,
};

pub fn status(self: Assignment, port: *const law.Port, allowed: u4) !Status {
    const first, const second = self.imports;
    const x = first orelse {
        if (self.reply != null) return error.Incomplete;
        const y = second orelse return .missing_both;
        return .{ .missing_first = @intCast(port.bindSecond(y, allowed)) };
    };
    const y = second orelse {
        if (self.reply != null) return error.Incomplete;
        return .{ .missing_second = @intCast(port.bindFirst(x, allowed)) };
    };
    if (!port.fits(x, y, allowed)) return error.Blocked;
    const reply = self.reply orelse return .waiting;
    const yes: u8 = if (reply == 0) 2 else 8;
    return .{ .returned = @intFromBool(port.demands[x][y] & yes != 0) };
}

pub fn encode(self: Assignment) [3]u8 {
    return .{
        if (self.imports[0]) |x| x else 4,
        if (self.imports[1]) |y| y else 4,
        if (self.reply) |r| r else 2,
    };
}

pub fn decode(bytes: [3]u8) !Assignment {
    const first, const second, const reply = bytes;
    if (first > 4 or second > 4 or reply > 2) return error.InvalidRecord;
    return .{
        .imports = .{
            if (first == 4) null else @intCast(first),
            if (second == 4) null else @intCast(second),
        },
        .reply = if (reply == 2) null else @intCast(reply),
    };
}
