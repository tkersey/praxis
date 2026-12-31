const std = @import("std");
pub const late = @import("late.zig");
pub const coordination = @import("coordination.zig");
pub const pending = @import("choice.zig");
pub const joint = @import("joint.zig");
pub const counter = @import("counter.zig");
pub const cleanup = @import("cleanup.zig");
pub const names = @import("names.zig");
pub const periodic = @import("periodic.zig");

test {
    _ = cleanup;
    _ = periodic;
}

const expect = std.testing.expect;
const equal = std.testing.expectEqual;

pub const vectors = [4][2]u8{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } };
const ids = [_]u8{ 0, 1, 2, 3 };
const bits = [_]u8{ 0, 1 };

fn bit(i: u8) u8 {
    return @as(u8, 1) << @intCast(i);
}

pub fn apply(f: u8, r: u8) u8 {
    return vectors[f][r];
}

pub fn compose(outer: u8, inner: u8) u8 {
    const left = apply(outer, apply(inner, 0));
    const right = apply(outer, apply(inner, 1));
    for (vectors, ids) |v, id| {
        if (v[0] == left and v[1] == right) return id;
    }
    unreachable;
}

pub fn residual(p: u8, q: u8, s: u8) u8 {
    var accepted: u8 = 0;
    candidate: for (ids) |x| {
        for (ids) |before| {
            if (p & bit(before) == 0) continue;
            for (ids) |after| {
                if (q & bit(after) == 0) continue;
                const actual = compose(after, compose(x, before));
                if (s & bit(actual) == 0) continue :candidate;
            }
        }
        accepted |= bit(x);
    }
    return accepted;
}

pub fn result(x: u8, y: u8, r: u8) u8 {
    return apply(x, r) ^ apply(y, r);
}

pub fn menu(x: u8, allowed: u8) u8 {
    var feasible: u8 = 0;
    candidate: for (ids) |y| {
        for (bits) |r| {
            if (allowed & bit(2 * r + result(x, y, r)) == 0) continue :candidate;
        }
        feasible |= bit(y);
    }
    return feasible;
}

pub const Phase = enum { open, armed, terminal };

pub const State = struct {
    x: u8,
    allowed: u8,
    phase: Phase = .open,
    y: u8 = 0,
    r: u8 = 0,

    pub fn view(self: State) u8 {
        return switch (self.phase) {
            .open => menu(self.x, self.allowed),
            .armed => 16,
            .terminal => 17,
        };
    }
};

pub const Action = union(enum) {
    activate: u8,
    reply: u8,
    stale: u8,
    remove: u8,
    add: u8,
};

pub fn action(index: u8) Action {
    return switch (index) {
        0...3 => .{ .activate = index },
        4...5 => .{ .reply = index - 4 },
        6...9 => .{ .stale = index - 6 },
        10...13 => .{ .remove = index - 10 },
        14...17 => .{ .add = index - 14 },
        else => unreachable,
    };
}

pub const Receipt = struct { r: u8, z: u8 };
pub const Output = union(enum) { ack, blocked, refused, ok, conflict, receipt: Receipt };
pub const Transition = struct { state: State, output: Output };

pub fn step(state: State, event: Action) Transition {
    var t = Transition{ .state = state, .output = .refused };
    switch (event) {
        .activate => |y| {
            if (state.phase != .open) {
                t.output = if (y == state.y) .ack else .conflict;
            } else if (menu(state.x, state.allowed) & bit(y) == 0) {
                t.output = .blocked;
            } else {
                t.state.phase = .armed;
                t.state.y = y;
                t.output = .ack;
            }
        },
        .reply => |r| {
            if (state.phase == .open) return t;
            if (state.phase == .terminal and state.r != r) {
                t.output = .conflict;
            } else {
                t.state.phase = .terminal;
                t.state.r = r;
                t.output = .{ .receipt = .{ .r = r, .z = result(state.x, state.y, r) } };
            }
        },
        .stale => {},
        .add, .remove => |i| {
            if (state.phase != .open) return t;
            if (event == .add) t.state.allowed |= bit(i) else t.state.allowed &= ~bit(i);
            t.output = .ok;
        },
    }
    return t;
}

fn open(history: u8) State {
    return .{ .x = history / 16, .allowed = history % 16 };
}

fn signature(history: u8, additions: u8, execute: bool) [4]u8 {
    const x = history >> 4;
    const s = (history & 15) | additions;
    var row: [4]u8 = @splat(0);
    for (ids) |y| {
        const z = x ^ y;
        const need = bit(z >> 1) | bit(2 + (z & 1));
        if ((s & need) == need) row[y] = if (execute) 1 + z else 1;
    }
    return row;
}

pub const Separator = struct { additions: u8, policy: u8, reply: ?u8 };

pub fn separate(left: u8, right: u8, execute: bool, amend: bool) ?Separator {
    const count: usize = if (amend) 16 else 1;
    for (0..count) |i| {
        const m: u8 = @intCast(i);
        const a = signature(left, m, execute);
        const b = signature(right, m, execute);
        for (a, b, ids) |u, v, y| {
            if (u == v) continue;
            const reply: ?u8 = if (u == 0 or v == 0)
                null
            else if ((u - 1) >> 1 != (v - 1) >> 1)
                0
            else
                1;
            return .{ .additions = m, .policy = y, .reply = reply };
        }
    }
    return null;
}

fn observe(history: u8, witness: Separator) u8 {
    var current = open(history);
    for (ids) |i| {
        if (witness.additions & bit(i) != 0) current = step(current, .{ .add = i }).state;
    }
    const r = witness.reply orelse return current.view() & bit(witness.policy);
    const armed = step(current, .{ .activate = witness.policy });
    std.debug.assert(armed.output == .ack);
    return step(armed.state, .{ .reply = r }).output.receipt.z;
}

test "K literal composition, erased input and correlated worlds" {
    const table = [4][4]u8{ .{ 0, 0, 0, 0 }, .{ 0, 1, 2, 3 }, .{ 3, 2, 1, 0 }, .{ 3, 3, 3, 3 } };
    for (ids) |outer| for (ids) |inner| {
        try equal(table[outer][inner], compose(outer, inner));
    };
    try equal(0, residual(1, 2, 6));
    var pointwise: u8 = 0;
    for (ids) |x| {
        const value = apply(x, 0);
        if (apply(1, 0) == value or apply(2, 0) == value) {
            if (apply(1, 1) == value or apply(2, 1) == value) pointwise |= bit(x);
        }
    }
    try equal(15, pointwise);
    try equal(2, residual(2, 2, 2) & residual(4, 4, 2));
    try equal(0, residual(6, 6, 2));
    try equal(15, residual(0, 15, 0));
}

test "two holes must jointly realize identity" {
    var count: usize = 0;
    for (ids) |x| for (ids) |y| {
        if (result(x, y, 0) == 0 and result(x, y, 1) == 1) count += 1;
    };
    try equal(4, count);
    try equal(10, menu(1, 7));
    try equal(2, menu(1, 5));
    try equal(1, menu(0, 5));
}

test "independent open signatures separate actual observations on fresh trials" {
    const modes = [_]struct { execute: bool, amend: bool, classes: usize }{
        .{ .execute = false, .amend = false, .classes = 10 },
        .{ .execute = true, .amend = false, .classes = 37 },
        .{ .execute = true, .amend = true, .classes = 64 },
    };
    for (modes) |mode| {
        var total: usize = 0;
        for (0..64) |i| {
            var seen = false;
            for (0..i) |j| {
                const u: u8 = @intCast(i);
                const v: u8 = @intCast(j);
                if (separate(u, v, mode.execute, mode.amend)) |witness| {
                    try expect(observe(u, witness) != observe(v, witness));
                } else seen = true;
            }
            if (!seen) total += 1;
        }
        try equal(mode.classes, total);
    }
}

test "the action-only mutant merges cuts that disagree on the first receipt" {
    const a = State{ .x = 0, .allowed = 5 };
    const b = State{ .x = 3, .allowed = 10 };
    try equal(a.view(), b.view());
    const left = step(a, .{ .activate = 0 });
    const right = step(b, .{ .activate = 0 });
    try equal(left.output, right.output);
    const first = step(left.state, .{ .reply = 0 });
    const second = step(right.state, .{ .reply = 0 });
    try equal(first.state.view(), second.state.view());
    try equal(0, first.output.receipt.z);
    try equal(1, second.output.receipt.z);
}

fn expectStable(state: State, event: Action, output: Output) !void {
    const observed = step(state, event);
    try equal(state, observed.state);
    try equal(output, observed.output);
}

fn checkActive(state: State) !void {
    for (ids) |i| {
        try expectStable(state, .{ .activate = i }, if (i == state.y) .ack else .conflict);
        try expectStable(state, .{ .stale = i }, .refused);
        try expectStable(state, .{ .add = i }, .refused);
        try expectStable(state, .{ .remove = i }, .refused);
    }
}

test "activation replay, one reply and terminal rights across all raw states" {
    var armed_count: usize = 0;
    var terminal_count: usize = 0;
    for (0..64) |i| {
        const state = open(@intCast(i));
        for (bits) |r| try expectStable(state, .{ .reply = r }, .refused);
        for (ids) |y| {
            try expectStable(state, .{ .stale = y }, .refused);
            const activate = Action{ .activate = y };
            const vector = signature(@intCast(i), 0, true)[y];
            if (vector == 0) {
                try expectStable(state, activate, .blocked);
                continue;
            }
            const activated = step(state, activate);
            try equal(Output.ack, activated.output);
            try equal(Phase.armed, activated.state.phase);
            try equal(y, activated.state.y);
            try checkActive(activated.state);
            armed_count += 1;
            for (bits) |r| {
                const submitted = step(activated.state, .{ .reply = r });
                const z = if (r == 0) (vector - 1) / 2 else (vector - 1) % 2;
                try equal(Output{ .receipt = .{ .r = r, .z = z } }, submitted.output);
                try equal(Phase.terminal, submitted.state.phase);
                try equal(r, submitted.state.r);
                try checkActive(submitted.state);
                try expectStable(submitted.state, .{ .reply = r }, submitted.output);
                try expectStable(submitted.state, .{ .reply = r ^ 1 }, .conflict);
                terminal_count += 1;
            }
        }
    }
    try equal(64, armed_count);
    try equal(128, terminal_count);
}

test "proposal races preserve the prospective argument and recompute eligibility" {
    var blocked: usize = 0;
    var changed: usize = 0;
    var same: usize = 0;
    var newly_eligible: usize = 0;
    for (0..64) |i| {
        const state = open(@intCast(i));
        for (10..18) |index| {
            const atom = bit(@intCast((index - 10) % 4));
            const allowed = if (index < 14) state.allowed & ~atom else state.allowed | atom;
            const edit = step(state, action(@intCast(index)));
            try equal(Output.ok, edit.output);
            try equal(State{ .x = state.x, .allowed = allowed }, edit.state);
            for (ids) |y| {
                const proposed = state.view() & bit(y) != 0;
                const eligible = signature(16 * state.x + allowed, 0, false)[y] != 0;
                const activate = Action{ .activate = y };
                const committed = step(edit.state, activate);
                if (!eligible) {
                    try expectStable(edit.state, activate, .blocked);
                    if (proposed) blocked += 1;
                    continue;
                }
                try equal(Output.ack, committed.output);
                try expectStable(committed.state, activate, .ack);
                if (!proposed) {
                    newly_eligible += 1;
                } else if (allowed == state.allowed) {
                    same += 1;
                } else changed += 1;
            }
        }
    }
    try equal(128, blocked);
    try equal(128, changed);
    try equal(256, same);
    try equal(128, newly_eligible);
}

pub fn scoped(
    handlers: [3]u2,
    outer: bool,
    show_receiver: bool,
    history: []const u16,
) struct { phase: u16, output: u32 } {
    for (history, 0..) |choice, i| {
        if (choice > 1) continue;
        for (history[i + 1 ..], i + 1..) |perform, j| {
            if (perform != 2 and perform != 3) continue;
            if (j + 1 < history.len) return .{ .phase = 5, .output = 0 };
            const receiver = if (outer) 2 else choice;
            const value = vectors[handlers[receiver]][perform - 2];
            const base = if (show_receiver) 2 + 2 * receiver else 2;
            return .{ .phase = 5, .output = base + value };
        }
        return .{ .phase = 4, .output = @intFromBool(i + 1 == history.len) };
    }
    return .{ .phase = 3, .output = 0 };
}

test "scoped histories use the first choice and the first subsequent perform" {
    const handlers = [3]u2{ 1, 2, 0 };
    const history = [_]u16{ 3, 1, 0, 2, 3 };
    const phases = [_]u16{ 3, 4, 4, 5, 5 };
    const outputs = [_]u32{ 0, 1, 0, 5, 0 };
    for (phases, outputs, 1..) |phase, output, n| {
        const observed = scoped(handlers, false, true, history[0..n]);
        try equal(phase, observed.phase);
        try equal(output, observed.output);
    }
    try equal(6, scoped(handlers, true, true, history[0..4]).output);
    try equal(3, scoped(handlers, false, false, history[0..4]).output);
}

/// Set a deadline at the observable boundary between scratch release
/// and publication of a verified answer.
pub const ExpireOnFree = struct {
    skip: usize = 0,
    signal: std.atomic.Value(bool) = .init(false),

    pub fn allocator(self: *ExpireOnFree) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = acquire,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = release,
        } };
    }

    fn acquire(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        return std.testing.allocator.rawAlloc(len, alignment, ra);
    }

    fn release(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *ExpireOnFree = @ptrCast(@alignCast(ctx));
        std.testing.allocator.rawFree(bytes, alignment, ra);
        if (self.skip == 0) self.signal.store(true, .monotonic) else self.skip -= 1;
    }
};
