const std = @import("std");
const Workspace = @import("workspace.zig");
const d = @import("praxis_data");
const q = @import("quotient.zig");

pub const Mode = enum { inspect, remove, edit };

fn bit(i: usize) u8 {
    return @as(u8, 1) << @intCast(i);
}

fn menu(replies: u8, mask: u8) u32 {
    var viable: u32 = 0;
    policy: for (0..bit(replies)) |f| {
        for (0..replies) |r| {
            const choice = (f >> @intCast(replies - 1 - r)) & 1;
            if (mask & bit(2 * r + choice) == 0) continue :policy;
        }
        viable |= @as(u32, 1) << @intCast(f);
    }
    return viable;
}

pub fn compile(alloc: std.mem.Allocator, replies: u8, mode: Mode, limits: q.Limits) !q.Result {
    var workspace = Workspace.init(alloc);
    defer workspace.deinit();
    var result = try derive(&workspace, replies, mode, limits);
    workspace.finish(&result);
    return result;
}

fn derive(workspace: *Workspace, replies: u8, mode: Mode, limits: q.Limits) !q.Result {
    if (replies < 1 or replies > 4) return error.InvalidDomain;
    const width = 2 * replies;
    const count = @as(usize, 1) << @intCast(width);
    const actions: u16 = switch (mode) {
        .inspect => 0,
        .remove => width,
        .edit => 2 * width,
    };
    if (count > limits.max_states or count * actions > limits.max_edges) return error.Exhausted;
    var work = limits;
    try work.charge(count * (1 + @as(usize, bit(replies)) * replies + actions));
    const states = try workspace.temporary(d.State, count);
    defer workspace.release(states);
    const edges = try workspace.temporary(d.Edge, count * actions);
    defer workspace.release(edges);
    for (states, 0..) |*state, i| {
        const mask: u8 = @intCast(i);
        state.* = .{ .sort = 0, .view = menu(replies, mask) };
        for (0..actions) |a| {
            const target = if (a < width) mask & ~bit(a) else mask | bit(a - width);
            edges[i * actions + a] = .{ .output = 0, .target = target };
        }
    }
    return q.minimize(
        workspace.allocator(),
        .{ .states = states, .edges = edges, .action_count = actions },
        work,
    );
}

pub fn encode3(mask: u8) !u5 {
    if (mask >= 64) return error.InvalidMask;
    var code: u8 = 0;
    for (0..3) |i| {
        const choices = (mask >> @intCast(4 - 2 * i)) & 3;
        if (choices == 0) return 0;
        code = 3 * code + (choices - 1);
    }
    return @intCast(1 + code);
}

pub fn decode3(code: u8) !u6 {
    if (code > 27) return error.InvalidCode;
    if (code == 0) return 0;
    var digits = code - 1;
    var mask: u6 = 0;
    for (0..3) |r| {
        mask |= @as(u6, @intCast(digits % 3 + 1)) << @intCast(2 * r);
        digits /= 3;
    }
    return mask;
}

pub fn view3(code: u8) !u32 {
    return menu(3, try decode3(code));
}

pub fn remove3(code: u8, atom: u8) !u5 {
    if (atom >= 6) return error.InvalidAtom;
    return encode3(@as(u8, try decode3(code)) & ~bit(atom));
}
