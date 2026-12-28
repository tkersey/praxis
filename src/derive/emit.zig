const std = @import("std");
const Workspace = @import("workspace.zig");
const law = @import("law");
const d = @import("praxis_data");
const q = @import("quotient.zig");
const factor = @import("factor.zig");

const Rows = struct {
    menus: [64]u8,
    selected: law.Port,
    fn lower(port: law.Port, budget: *q.Limits) !Rows {
        var rows: Rows = undefined;
        for (port.demands, 0..) |demands, x| {
            try budget.charge(4 * 4 + 16 * 4 + 4);
            var target: [4]u64 = undefined;
            for (demands, 0..) |demand, y| target[y] = demand;
            const cover = switch (try factor.lift(&.{ 1, 2, 4, 8 }, &target)) {
                .exact => |value| value,
                .impossible => return error.InvalidCertificate,
            };
            for (0..16) |s| {
                rows.menus[x * 16 + s] = @intCast(try factor.answers(s, cover.groups()));
            }
            for (cover.groups(), 0..) |group, y| {
                if (group != demands[y]) return error.InvalidCertificate;
                rows.selected.demands[x][y] = @intCast(group);
            }
        }
        return rows;
    }
};

fn active(
    row: []d.Edge,
    tests: []const d.catalog.Action,
    here: u32,
    choice: u2,
    receipts: [2]u32,
    terminals: u32,
    consumed: ?u1,
) void {
    for (row, tests) |*edge, event| {
        edge.* = switch (law.protocol.bound(choice, consumed, event)) {
            .ack => .{ .target = here, .output = 1 },
            .conflict => .{ .target = here, .output = 3 },
            .refused => .{ .target = here, .output = 4 },
            .consume => |r| .{ .target = terminals + r, .output = receipts[r] },
            .replay => |r| .{ .target = here, .output = receipts[r] },
        };
    }
}

pub fn lower(
    alloc: std.mem.Allocator,
    port: law.Port,
    promise: law.Promise,
    budget: *q.Limits,
) !struct { selected: law.Port, quotient: q.Result } {
    const rows = try Rows.lower(port, budget);
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try emitMachine(&workspace, &rows, promise, budget);
    workspace.finish(&result);
    return .{ .selected = rows.selected, .quotient = result };
}

fn emitMachine(
    workspace: *Workspace,
    rows: *const Rows,
    promise: law.Promise,
    budget: *q.Limits,
) !q.Result {
    const tests = promise.profile.tests();
    const actions: u16 = @intCast(tests.len);
    var armed_count: u32 = 0;
    if (actions > 0) {
        try budget.charge(rows.menus.len);
        for (rows.menus) |menu| armed_count += @popCount(menu);
    }
    const open_count: u32 = rows.menus.len;
    const terminal_base = open_count + armed_count;
    const count = terminal_base + 2 * armed_count;
    const num_edges = count * actions;
    if (count > budget.max_states or num_edges > budget.max_edges) return error.Exhausted;
    try budget.charge(count + num_edges);
    const states = try workspace.temporary(d.State, count);
    defer workspace.release(states);
    const edges = try workspace.temporary(d.Edge, num_edges);
    defer workspace.release(edges);

    var armed: u32 = open_count;
    var terminal: u32 = terminal_base;
    for (rows.menus, 0..) |menu, i| {
        try budget.charge(0);
        states[i] = .{ .sort = 0, .view = menu };
        const here: u32 = @intCast(i);
        for (edges[i * actions ..][0..actions], tests) |*edge, event| {
            const transition = law.protocol.open(@truncate(here), @intCast(menu), event);
            switch (transition) {
                .arm => |y| {
                    edge.* = .{ .target = armed, .output = 1 };
                    const group = rows.selected.demands[i / 16][y];
                    const receipts = [2]u32{
                        promise.receipt(0, @truncate(group >> 1)),
                        promise.receipt(1, @truncate(group >> 3)),
                    };
                    for ([_]?u1{ null, 0, 1 }) |consumed| {
                        const id = if (consumed) |r| terminal + r else armed;
                        states[id] = if (consumed == null)
                            .{ .sort = 1, .view = 16 }
                        else
                            .{ .sort = 2, .view = 17 };
                        const row = edges[id * actions ..][0..actions];
                        active(row, tests, id, y, receipts, terminal, consumed);
                    }
                    armed += 1;
                    terminal += 2;
                },
                .blocked => edge.* = .{ .target = here, .output = 2 },
                .refused => edge.* = .{ .target = here, .output = 4 },
                .update => |allowed| edge.* = .{ .target = here / 16 * 16 + allowed, .output = 5 },
            }
        }
    }
    if (armed != terminal_base or terminal != count) return error.InvalidMachine;
    return q.minimizeWithin(
        workspace.allocator(),
        .{ .states = states, .edges = edges, .action_count = actions },
        budget,
    );
}

pub fn scoped(alloc: std.mem.Allocator, source: law.Scope, budget: *q.Limits) !q.Result {
    const states = std.enums.values(law.Scope.State);
    const actions = std.enums.values(law.Scope.Action);
    var rows: [states.len]d.State = undefined;
    var edges: [states.len * actions.len]d.Edge = undefined;
    if (rows.len > budget.max_states or edges.len > budget.max_edges) return error.Exhausted;
    try budget.charge(rows.len + edges.len);
    for (states, 0..) |state, i| {
        rows[i] = .{ .sort = state.phase(), .view = 0 };
        for (actions, 0..) |action, j| {
            const step = source.advance(state, action);
            edges[i * actions.len + j] = .{
                .target = @backingInt(step.state),
                .output = step.output,
            };
        }
    }
    return q.minimizeWithin(
        alloc,
        .{ .states = &rows, .action_count = actions.len, .edges = &edges },
        budget,
    );
}
