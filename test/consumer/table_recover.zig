const std = @import("std");
const check = @import("check");
const run = @import("run");
const d = @import("praxis_data");
const Row = struct { class: u32, sort: u16, view: u32, edges: []const d.Edge };

const Program = struct { plan: *const check.CheckedPlan, entries: []const u32 };

pub fn load(init: std.process.Init) !Program {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    var directory: [64 + 256]u8 = undefined;
    if (args.len != 2 or args[1].len <= 128 or args[1].len > 2 * directory.len)
        return error.InvalidDirectory;
    const trusted = try std.fmt.hexToBytes(&directory, args[1]);
    const id = check.Identity{ .binding = trusted[0..32].*, .digest = trusted[32..64].* };
    const limits = check.Limits{ .max_bytes = 64 * 1024, .max_states = 256, .max_edges = 256 * 18 };
    var buffer: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    const image = try reader.interface.allocRemaining(alloc, .limited(limits.max_bytes));
    const plan = try check.admit(init.gpa, image, id, limits);
    errdefer plan.deinit();

    const actions = plan.machine().action_count;
    if (actions > 18) return error.InvalidAlphabet;
    const entries = trusted[64..];
    const starts = try alloc.alloc(u32, entries.len);
    for (starts, entries) |*start, class| {
        start.* = (try run.enter(plan, .{ .identity = id, .class = class })).class;
    }
    return .{ .plan = plan, .entries = starts };
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const program = try load(init);
    const plan = program.plan;
    defer plan.deinit();
    const id = plan.identity();
    const actions = plan.machine().action_count;
    const rows = try alloc.alloc(Row, plan.machine().states.len);
    for (rows, 0..) |*row, class| {
        const start = run.Cut{ .identity = id, .class = @intCast(class) };
        var saved: [run.cut_size]u8 = undefined;
        const cut = try run.restore(plan, try run.freeze(plan, start, &saved));
        const state = try run.view(plan, cut);
        const edges = try alloc.alloc(d.Edge, actions);
        for (edges, 0..) |*edge, a| {
            const next = try run.step(plan, cut, @intCast(a));
            edge.* = .{ .output = next.output, .target = next.cut.class };
        }
        try std.testing.expectError(error.InvalidAction, run.step(plan, cut, actions));
        row.* = .{ .class = cut.class, .sort = state.sort, .view = state.view, .edges = edges };
    }
    const report = try std.json.Stringify.valueAlloc(alloc, .{
        .actions = actions,
        .states = plan.machine().states.len,
        .entries = program.entries,
        .rows = rows,
    }, .{});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
