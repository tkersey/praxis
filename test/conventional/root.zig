const std = @import("std");

fn bit(atom: u8) u8 {
    return @as(u8, 1) << @intCast(atom);
}

fn answer(x: u8, y: u8, reply: u8) u8 {
    const mask = bit(1 - reply);
    return @intFromBool(x & mask != y & mask);
}

pub fn fits(x: u8, y: u8, allowed: u8) bool {
    const first = bit(answer(x, y, 0));
    const second = bit(2 + answer(x, y, 1));
    return allowed & first != 0 and allowed & second != 0;
}

pub const History = struct {
    x: u8,
    allowed: u8,
    accepted: union(enum) {
        open,
        armed: u8,
        done: struct { y: u8, r: u8, receipt: u32 },
    } = .open,

    pub fn view(self: History) u8 {
        switch (self.accepted) {
            .open => {
                var menu: u8 = 0;
                for ([_]u8{ 0, 1, 2, 3 }) |y| {
                    if (fits(self.x, y, self.allowed)) menu |= bit(y);
                }
                return menu;
            },
            .armed => return 16,
            .done => return 17,
        }
    }

    pub fn dispatch(self: *History, actions: u16, index: u16) !u32 {
        if (index >= actions or index >= 18) return error.InvalidAction;
        const move: u8 = @intCast(index);
        if (move < 4) {
            switch (self.accepted) {
                .armed => |y| return if (move == y) 1 else 3,
                .done => |done| return if (move == done.y) 1 else 3,
                .open => {
                    if (!fits(self.x, move, self.allowed)) return 2;
                    self.accepted = .{ .armed = move };
                    return 1;
                },
            }
        }
        if (move < 6) {
            const r = move - 4;
            switch (self.accepted) {
                .open => return 4,
                .done => |done| return if (done.r == r) done.receipt else 3,
                .armed => |y| {
                    const receipt: u32 = 6 + 3 * r + answer(self.x, y, r);
                    self.accepted = .{ .done = .{ .y = y, .r = r, .receipt = receipt } };
                    return receipt;
                },
            }
        }
        if (move < 10 or self.accepted != .open) return 4;
        if (move < 14) {
            self.allowed &= ~bit(move - 10);
        } else {
            self.allowed |= bit(move - 14);
        }
        return 5;
    }
};

test "P1.5 C manual checker and dispatch on the §3.7 trace" {
    const equal = std.testing.expectEqual;
    var history = History{ .x = 1, .allowed = 7 };
    try equal(10, history.view());
    try std.testing.expectError(error.InvalidAction, history.dispatch(10, 11));
    try equal(5, try history.dispatch(18, 11));
    try equal(2, history.view());
    try equal(2, try history.dispatch(18, 3));
    try equal(1, try history.dispatch(18, 1));
    try equal(9, try history.dispatch(18, 5));
    const done = history;
    try equal(1, try history.dispatch(18, 1));
    try equal(3, try history.dispatch(18, 0));
    try equal(9, try history.dispatch(18, 5));
    try equal(3, try history.dispatch(18, 4));
    try equal(4, try history.dispatch(18, 15));
    try equal(done, history);
}
