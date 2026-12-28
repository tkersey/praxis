const std = @import("std");
const Run = @import("detached.zig");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Mode = enum { inspect, remove, edit };
const Edge = struct { output: usize, target: usize };
const Row = struct { class: usize, view: usize, edges: []const Edge };
const Table = struct { states: usize, actions: usize, rows: []const Row };

fn expand(r: *Run, report: []const u8, count: usize) !Table {
    const plan = try r.parse(struct {
        states: usize,
        actions: usize,
        entries: []const usize,
        rows: []const struct { class: usize, sort: usize, view: usize, edges: []const Edge },
    }, report);
    try equal(count, plan.entries.len);
    try equal(plan.states, plan.rows.len);
    for (plan.rows, 0..) |row, id| {
        try equal(id, row.class);
        try equal(0, row.sort);
    }
    const rows = try r.arena.alloc(Row, count);
    for (rows, plan.entries) |*row, id| {
        try expect(id < plan.states);
        const state = plan.rows[id];
        row.* = .{ .class = id, .view = state.view, .edges = state.edges };
    }
    return .{ .states = plan.states, .actions = plan.actions, .rows = rows };
}

fn menu(permissions: []const bool) usize {
    const replies = permissions.len / 2;
    const count = @as(usize, 1) << @intCast(replies);
    var result: usize = 0;
    for (0..count) |policy| {
        var digits = policy;
        for (0..replies) |i| {
            const reply = replies - 1 - i;
            if (!permissions[2 * reply + digits % 2]) break;
            digits /= 2;
        } else result |= @as(usize, 1) << @intCast(policy);
    }
    return result;
}

fn unpack(mask: usize) [8]bool {
    var permissions: [8]bool = undefined;
    var rest = mask;
    for (&permissions) |*allowed| {
        allowed.* = rest % 2 == 1;
        rest /= 2;
    }
    return permissions;
}

fn pack(permissions: []const bool) usize {
    var mask: usize = 0;
    for (0..permissions.len) |i| {
        mask = 2 * mask + @intFromBool(permissions[permissions.len - 1 - i]);
    }
    return mask;
}

fn verify(table: Table, n: usize, mode: Mode, full: bool) !void {
    const width = 2 * n;
    const count = std.math.pow(usize, 4, n);
    const actions = switch (mode) {
        .inspect => 0,
        .remove => width,
        .edit => 2 * width,
    };
    try equal(count, table.rows.len);
    try equal(actions, table.actions);
    try equal(if (full or mode == .edit) count else 1 + std.math.pow(usize, 3, n), table.states);
    var classes: std.StaticBitSet(256) = .empty;
    for (table.rows, 0..) |row, mask| {
        if (full) try equal(mask, row.class);
        try expect(row.class < table.states);
        classes.set(row.class);
        const permissions = unpack(mask);
        try equal(menu(permissions[0..width]), row.view);
        try equal(actions, row.edges.len);
        for (row.edges, 0..) |edge, action| {
            var next = permissions;
            next[action % width] = action >= width;
            const successor = table.rows[pack(next[0..width])];
            try equal(Edge{ .output = 0, .target = successor.class }, edge);
            try equal(menu(next[0..width]), successor.view);
        }
    }
    try equal(table.states, classes.count());
}

const Trial = struct {
    trusted: []const u8,
    input: []const u8,
    rows: []const Row,

    fn afterAddingAtom4(self: Trial, mask: usize) !usize {
        const target = self.rows[mask].edges[10].target;
        for (self.rows) |row| if (row.class == target) return row.view;
        return error.MissingSuccessor;
    }
};

fn check(r: *Run, n: usize, mode: Mode) !Trial {
    const replies = [_]u8{'0' + @as(u8, @intCast(n))};
    const control = try r.run(&.{ r.args[1], &replies, @tagName(mode) }, "");
    try verify(try r.parse(Table, control), n, mode, true);

    const issued = try r.run(&.{ r.args[0], &replies, @tagName(mode) }, "");
    const count = std.math.pow(usize, 4, n);
    const boundary = 64 + count;
    try expect(issued.len > boundary);
    const trusted = try r.hex(issued[0..boundary]);
    const input = issued[boundary..];
    const report = try r.run(&.{ r.args[2], trusted }, input);
    const table = try expand(r, report, count);
    try verify(table, n, mode, false);
    return .{ .trusted = trusted, .input = input, .rows = table.rows };
}

fn goals(r: *Run) !void {
    const full = try r.parse(Table, try r.run(&.{ r.args[1], "2", "inspect" }, ""));
    try verify(full, 2, .inspect, true);
    var records = std.Io.Reader.fixed(try r.run(&.{ r.args[0], "--goals" }, ""));
    var first: []const u8 = undefined;
    var merges: usize = 0;
    var states: usize = 0;
    for (0..256) |goal| {
        const size = try records.takeByte();
        const trusted = try r.hex(try records.take(66));
        const input = try records.take(size);
        if (goal == 0) first = trusted;
        if (goal == 1) try r.reject(&.{ r.args[2], first }, input, "WrongPlan");
        const plan = try expand(r, try r.run(&.{ r.args[2], trusted }, input), 2);
        try equal(0, plan.actions);
        const masks = [_]usize{ goal % 16, goal / 16 };
        var menus: [2]usize = undefined;
        for (masks, plan.rows, &menus) |mask, row, *value| {
            const permissions = unpack(mask);
            value.* = menu(permissions[0..4]);
            try equal(value.*, full.rows[mask].view);
            try equal(value.*, row.view);
            try equal(0, row.edges.len);
        }
        if (goal == 0x69) try equal([2]usize{ 2, 4 }, menus);
        if (goal == 255) try equal([2]usize{ 15, 15 }, menus);
        const merged = menus[0] == menus[1];
        try equal(merged, plan.rows[0].class == plan.rows[1].class);
        try equal(if (merged) @as(usize, 1) else 2, plan.states);
        merges += @intFromBool(merged);
        states += plan.states;
    }
    try equal(0, records.bufferedLen());
    try equal(58, merges);
    try equal(454, states);
}

pub fn compare(r: *Run) ![]const u8 {
    if (r.args.len != 3) return error.InvalidArguments;
    try goals(r);
    var entries: usize = 0;
    var transitions: usize = 0;
    for (1..5) |n| {
        const inspect = try check(r, n, .inspect);
        const remove = try check(r, n, .remove);
        const edit = try check(r, n, .edit);
        for ([_]Trial{ inspect, remove, edit }) |trial| {
            entries += trial.rows.len;
            for (trial.rows) |row| transitions += row.edges.len;
        }
        try r.reject(&.{ r.args[2], inspect.trusted }, remove.input, "WrongPlan");
        if (n == 3) {
            try equal(remove.rows[0].class, remove.rows[5].class);
            try equal(0, try edit.afterAddingAtom4(0));
            try equal(1, try edit.afterAddingAtom4(5));
        }
    }
    return std.fmt.allocPrint(
        r.arena,
        "Checked 512 policy menus over 256 goals with 58 merges and 198 splits.\n" ++
            "Checked {d} amendment entries and {d} transitions per executable.\n",
        .{ entries, transitions },
    );
}
