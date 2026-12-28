const Action = @import("praxis_data").catalog.Action;

pub const Open = union(enum) { arm: u2, blocked, refused, update: u4 };

pub fn open(allowed: u4, menu: u4, event: Action) Open {
    return switch (event) {
        .activate => |y| if (menu & (@as(u4, 1) << y) == 0) .blocked else .{ .arm = y },
        .reply, .stale => .refused,
        .remove => |atom| .{ .update = allowed & ~(@as(u4, 1) << atom) },
        .add => |atom| .{ .update = allowed | (@as(u4, 1) << atom) },
    };
}

pub const Bound = union(enum) { ack, conflict, refused, consume: u1, replay: u1 };

pub fn bound(choice: u2, consumed: ?u1, event: Action) Bound {
    return switch (event) {
        .activate => |y| if (y == choice) .ack else .conflict,
        .reply => |reply| if (consumed) |prior|
            if (reply == prior) .{ .replay = prior } else .conflict
        else
            .{ .consume = reply },
        .stale, .remove, .add => .refused,
    };
}
