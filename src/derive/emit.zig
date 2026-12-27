const std = @import("std");
const Workspace = @import("workspace.zig");
const law = @import("law");
const d = @import("praxis_data");
const q = @import("quotient.zig");
const factor = @import("factor.zig");

const Rows = struct {
    menus: [64]u8,
    outputs: [4][4][2]u1,
    fn lower(term: law.Term, budget: *q.Limits) !Rows {
        try budget.charge(2 * @as(u64, term.len) + 32 + 16);
        const port = try law.derive(term);
        var rows: Rows = undefined;
        for (port.demands, 0..) |demands, x| {
            try budget.charge(4 * 4 + 16 * 4);
            var target: [4]u64 = undefined;
            for (demands, 0..) |demand, y| target[y] = demand;
            const cover = (try factor.lift(&.{ 1, 2, 4, 8 }, &target)).exact;
            for (0..16) |s| {
                rows.menus[x * 16 + s] = @intCast(try factor.answers(s, cover.groups()));
            }
            for (cover.groups(), 0..) |group, y| {
                rows.outputs[x][y] = .{ @truncate(group >> 1), @truncate(group >> 3) };
            }
        }
        return rows;
    }
};

fn active(
    row: []d.Edge,
    here: u32,
    choice: u16,
    receipts: [2]u32,
    terminals: u32,
    consumed: ?u1,
) void {
    for (row, 0..) |*edge, a| {
        if (a < 4) {
            edge.* = .{ .target = here, .output = if (a == choice) 1 else 3 };
        } else if (a < 6) {
            const reply: u1 = @intCast(a - 4);
            edge.* = if (consumed != null and consumed.? != reply)
                .{ .target = here, .output = 3 }
            else
                .{ .target = terminals + reply, .output = receipts[reply] };
        } else edge.* = .{ .target = here, .output = 4 };
    }
}

pub fn lower(
    alloc: std.mem.Allocator,
    term: law.Term,
    promise: law.Promise,
    budget: *q.Limits,
) !q.Result {
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try emitMachine(&workspace, term, promise, budget);
    workspace.finish(&result);
    return result;
}

fn populateArmed(
    states: []d.State,
    edges: []d.Edge,
    actions: usize,
    armed: u32,
    terminal: u32,
    choice: u16,
    outputs: [2]u1,
    promise: law.Promise,
) void {
    const receipts = [2]u32{
        promise.receipt(0, outputs[0]),
        promise.receipt(1, outputs[1]),
    };
    states[armed] = .{ .sort = 1, .view = 16 };
    active(
        edges[@as(usize, armed) * actions ..][0..actions],
        armed,
        choice,
        receipts,
        terminal,
        null,
    );
    for (0..2) |r| {
        const done = terminal + @as(u32, @intCast(r));
        states[done] = .{ .sort = 2, .view = 17 };
        active(
            edges[@as(usize, done) * actions ..][0..actions],
            done,
            choice,
            receipts,
            terminal,
            @intCast(r),
        );
    }
}

fn emitMachine(
    workspace: *Workspace,
    term: law.Term,
    promise: law.Promise,
    budget: *q.Limits,
) !q.Result {
    const rows = try Rows.lower(term, budget);
    const actions = promise.profile.actionCount();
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
        for (edges[i * actions ..][0..actions], 0..) |*edge, a| {
            if (a < 4) {
                if (menu & (@as(u8, 1) << @intCast(a)) == 0) {
                    edge.* = .{ .target = here, .output = 2 };
                    continue;
                }
                edge.* = .{ .target = armed, .output = 1 };
                populateArmed(
                    states,
                    edges,
                    actions,
                    armed,
                    terminal,
                    @intCast(a),
                    rows.outputs[i / 16][a],
                    promise,
                );
                armed += 1;
                terminal += 2;
            } else if (a < 10) {
                edge.* = .{ .target = here, .output = 4 };
            } else {
                const atom = @as(u32, 1) << @intCast((a - 10) % 4);
                edge.* = .{ .target = if (a < 14) here & ~atom else here | atom, .output = 5 };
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
