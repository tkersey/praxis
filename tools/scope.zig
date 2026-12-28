const std = @import("std");
const Run = @import("detached.zig");
const Edge = struct { output: u8, target: usize };
const Row = struct { class: usize, sort: u8, view: u8, edges: [4]Edge };
const Plan = struct { actions: usize, states: usize, entries: [1]usize, rows: []const Row };

const next = [_][4]u8{
    .{ 1, 2, 0, 0 },
    .{ 1, 1, 3, 4 },
    .{ 2, 2, 5, 6 },
    @splat(3),
    @splat(4),
    @splat(5),
    @splat(6),
};
const bits = [4][2]u8{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } };

fn compareProgram(code: u8, full: *std.Io.Reader, plan: Plan) !void {
    const handlers = [3]u8{ code % 4, code / 4 % 4, code / 16 % 4 };
    const outer = code & 64 != 0;
    const visible = code >= 128;
    const split = !outer and (visible or handlers[0] != handlers[1]);
    const count: usize = if (split) 4 else 3;
    if (plan.actions != 4 or plan.states != count or plan.rows.len != count)
        return error.WrongDimensions;

    var reached: [next.len]usize = undefined;
    reached[0] = plan.entries[0];
    var seen: [4]bool = @splat(false);
    for (next, 0..) |targets, h| {
        const class = reached[h];
        if (class >= count) return error.InvalidTarget;
        seen[class] = true;
        const row = plan.rows[class];
        const sort: u8 = if (h == 0) 3 else if (h <= 2) 4 else 5;
        if (row.class != class or row.sort != sort or row.view != 0) return error.WrongState;
        for (targets, row.edges, 0..) |target, edge, action| {
            var output: u8 = 0;
            if (target == h) {
                if (edge.target != class) return error.ChangedOnRefusal;
            } else {
                reached[target] = edge.target;
                output = 1;
                if (sort == 4) {
                    const receiver: u8 = if (outer) 2 else @intCast(h - 1);
                    output = 2 + bits[handlers[receiver]][action - 2];
                    if (visible) output += 2 * receiver;
                }
            }
            if (edge.output != output) return error.WrongReceipt;
            if (!std.mem.eql(u8, try full.take(3), &.{ sort, output, target }))
                return error.WrongHistory;
        }
    }
    if ((reached[1] != reached[2]) != split or
        std.mem.findScalar(bool, seen[0..count], false) != null)
        return error.WrongPartition;
}

pub fn compare(r: *Run) ![]const u8 {
    if (r.args.len != 3) return error.ExpectedIssuerControlRunner;
    const records = try r.run(r.args[0..1], "");
    const histories = try r.run(r.args[1..2], "");
    if (records.len != 256 * 67 + 59040 or histories.len != 256 * next.len * 4 * 3)
        return error.WrongSize;
    var images = std.Io.Reader.fixed(records);
    var full = std.Io.Reader.fixed(histories);
    var hidden: []const u8 = undefined;
    var states: usize = 0;
    for (0..256) |code| {
        const size = try images.takeInt(u16, .little);
        const directory = try r.hex(try images.take(65));
        const image = try images.take(size);
        if (code == 49) hidden = directory;
        if (code == 49 + 128) try r.reject(&.{ r.args[2], hidden }, image, "WrongPlan");
        const report = try r.run(&.{ r.args[2], directory }, image);
        const plan = try r.parse(Plan, report);
        try compareProgram(@intCast(code), &full, plan);
        if (size != 100 + 38 * plan.states) return error.WrongImageSize;
        states += plan.states;
    }
    if (states != 880 or images.bufferedLen() != 0) return error.WrongInventory;
    return "Checked 7,168 scoped transitions per arm across 256 programs and 880 derived rows.\n";
}
