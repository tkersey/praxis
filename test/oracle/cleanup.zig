const std = @import("std");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;

pub const depth_max = 12;
const cancellation_max = 24;
pub const Reason = union(enum) {
    returned: bool,
    failed: u8,
    cancelled: u8,
    disposed,
    cleanup_failed: u8,
};

pub const Binding = struct {
    subject: u16,
    acquisition: usize,
    revision: usize,
};

pub const Visit = struct {
    resource: u8,
    saved: ?Reason = null,
    phase: enum { pending, yield_before, waiting, yield_after, complete, failed } = .pending,
    cancellations: [cancellation_max]u8 = @splat(0),
    recorded: usize = 0,
    failure: ?u8 = null,
};

pub const Trace = struct {
    root: Reason,
    primary: Reason,
    subject: u16,
    visits: [depth_max]Visit = @splat(.{ .resource = 0 }),
    count: usize,
    finished: usize = 0,
    secondary: [depth_max]u8 = @splat(0),
    failures: usize = 0,
    cancellation_limit: usize,

    pub fn start(subject: u16, root: Reason, acquired: []const u8, limit: usize) !Trace {
        if (acquired.len > depth_max) return error.TooDeep;
        if (limit > cancellation_max) return error.TooManyCancellations;
        var t = Trace{
            .subject = subject,
            .root = root,
            .primary = root,
            .count = acquired.len,
            .cancellation_limit = limit,
        };
        for (acquired, 0..) |resource, i| t.visits[acquired.len - 1 - i].resource = resource;
        return t;
    }

    pub fn current(t: *const Trace) ?Visit {
        if (t.finished == t.count) return null;
        return t.visits[t.finished];
    }

    pub fn request(t: *const Trace) ?Binding {
        const visit = t.current() orelse return null;
        if (visit.phase != .waiting) return null;
        return .{
            .subject = t.subject,
            .acquisition = t.count - 1 - t.finished,
            .revision = visit.recorded,
        };
    }

    pub fn advance(t: *Trace) !void {
        if (t.finished == t.count) return error.Settled;
        const visit = &t.visits[t.finished];
        switch (visit.phase) {
            .pending => {
                visit.saved = t.primary;
                visit.phase = .yield_before;
            },
            .yield_before => visit.phase = .waiting,
            .waiting => return error.AwaitingReply,
            .yield_after => {
                if (visit.failure) |code| {
                    if (t.primary == .returned) {
                        t.primary = .{ .cleanup_failed = code };
                    } else {
                        t.secondary[t.failures] = code;
                        t.failures += 1;
                    }
                    visit.phase = .failed;
                } else visit.phase = .complete;
                t.finished += 1;
            },
            .complete, .failed => unreachable,
        }
    }

    pub fn cancel(t: *Trace, reason: u8) !void {
        if (t.finished == t.count) return error.Settled;
        var total: usize = 0;
        for (t.visits[0..t.count]) |past| total += past.recorded;
        if (total == t.cancellation_limit) return error.LogFull;
        const visit = &t.visits[t.finished];
        visit.cancellations[visit.recorded] = reason;
        visit.recorded += 1;
    }

    pub fn reply(t: *Trace, binding: Binding, failure: ?u8) !void {
        const pending = t.request() orelse return error.NotWaiting;
        if (!std.meta.eql(pending, binding)) return error.WrongRequest;
        const visit = &t.visits[t.finished];
        visit.failure = failure;
        visit.phase = .yield_after;
    }
};

test "§5.4 the first cleanup failure outranks only a normal result" {
    const first: Reason = .{ .cleanup_failed = 30 };
    const Table = struct { initial: Reason, primary: Reason, secondary: []const u8 };
    const failed: Reason = .{ .failed = 4 };
    const cancelled: Reason = .{ .cancelled = 7 };
    for ([_]Table{
        .{ .initial = .{ .returned = true }, .primary = first, .secondary = &.{ 20, 10 } },
        .{ .initial = failed, .primary = failed, .secondary = &.{ 30, 20, 10 } },
        .{ .initial = cancelled, .primary = cancelled, .secondary = &.{ 30, 20, 10 } },
        .{ .initial = .disposed, .primary = .disposed, .secondary = &.{ 30, 20, 10 } },
    }) |row| {
        var t = try Trace.start(55, row.initial, "ABC", 0);
        for ("CBA", [_]u8{ 30, 20, 10 }, 0..) |resource, code, i| {
            try equal(i, t.finished);
            try equal(resource, t.current().?.resource);
            try expect(t.current().?.phase == .pending);
            try t.advance();
            const saved = if (i == 0) row.initial else row.primary;
            try equal(saved, t.current().?.saved.?);
            try expect(t.current().?.phase == .yield_before);
            try t.advance();
            try fails(error.AwaitingReply, t.advance());
            try t.reply(t.request().?, code);
            try expect(t.current().?.phase == .yield_after);
            try t.advance();
            try equal(saved, t.visits[i].saved.?);
            try expect(t.visits[i].phase == .failed);
            try equal(code, t.visits[i].failure.?);
        }
        try equal(row.initial, t.root);
        try equal(row.primary, t.primary);
        try std.testing.expectEqualSlices(u8, row.secondary, t.secondary[0..t.failures]);
        try expect(t.current() == null);
        try fails(error.Settled, t.advance());
    }
}

test "§6.3 cancellation rebinds a wait without restarting or repeating cleanup" {
    const root: Reason = .{ .cancelled = 9 };
    var t = try Trace.start(1, root, "XX", 4);
    try t.advance();
    try t.advance();
    const old = t.request().?;
    try t.cancel(2);
    const middle = t.request().?;
    try t.cancel(3);
    const live = t.request().?;
    const snapshot = t;
    try fails(error.WrongRequest, t.reply(old, 1));
    try fails(error.WrongRequest, t.reply(middle, 2));
    var foreign = live;
    foreign.subject = 7;
    try fails(error.WrongRequest, t.reply(foreign, 3));
    try equal(snapshot, t);
    try equal([2]u8{ 2, 3 }, t.current().?.cancellations[0..2].*);
    try equal(root, t.current().?.saved.?);
    try t.reply(live, null);
    try fails(error.NotWaiting, t.reply(live, 4));
    try t.advance();
    try expect(t.visits[0].phase == .complete);
    try t.advance();
    try t.cancel(5);
    try t.advance();
    try fails(error.WrongRequest, t.reply(middle, null));
    try t.reply(t.request().?, null);
    try t.cancel(6);
    try fails(error.LogFull, t.cancel(7));
    try t.advance();
    try fails(error.Settled, t.cancel(7));
    try equal([2]u8{ 5, 6 }, t.visits[1].cancellations[0..2].*);
    try equal(root, t.primary);
    try equal(2, t.finished);
    try equal(0, t.failures);
}

test "§5.4 all failure subsets of twelve retained resources settle in reverse order" {
    const root: Reason = .{ .returned = false };
    const empty = try Trace.start(0, root, "", 0);
    try expect(empty.current() == null);
    try fails(error.TooDeep, Trace.start(0, root, "ABCDEFGHIJKLM", 0));
    for (0..4096) |mask| {
        var t = try Trace.start(7, root, "ABCDEFGHIJKL", 0);
        var expected: [12]u8 = undefined;
        var n: usize = 0;
        for ("LKJIHGFEDCBA", 0..) |resource, i| {
            try equal(resource, t.current().?.resource);
            try t.advance();
            try t.advance();
            const failed = mask >> @intCast(i) & 1 != 0;
            try t.reply(t.request().?, if (failed) resource else null);
            try t.advance();
            if (failed) {
                expected[n] = resource;
                n += 1;
            }
        }
        try equal(12, t.finished);
        try equal(if (n == 0) root else Reason{ .cleanup_failed = expected[0] }, t.primary);
        try std.testing.expectEqualSlices(u8, expected[@min(1, n)..n], t.secondary[0..t.failures]);
    }
}
