const std = @import("std");
const run = @import("root.zig");
const check = @import("check");

pub const LatePlan = opaque {
    fn checked(self: *const LatePlan) *const check.CheckedPlan {
        return @ptrCast(self);
    }

    pub fn deinit(self: *const LatePlan) void {
        self.checked().deinit();
    }
};

pub fn admitLate(alloc: std.mem.Allocator, bytes: []const u8, expected: check.Identity, limits: check.Limits) !*const LatePlan {
    const plan = try check.admit(alloc, bytes, expected, limits);
    errdefer plan.deinit();
    const m = plan.machine();
    if (m.states.len < 2 or m.action_count < 3 or m.action_count > 258) return error.InvalidLatePlan;
    const terminal = m.states.len - 1;
    for (m.states, 0..) |state, i| {
        if (state.view != 0 or state.sort != @intFromBool(i == terminal)) return error.InvalidLatePlan;
        for (m.edges[i * m.action_count ..][0..m.action_count], 0..) |edge, action| {
            if (i == terminal) {
                if (edge.output != 3 or edge.target != terminal) return error.InvalidLatePlan;
            } else if (action < 2) {
                if (edge.output != 0 or edge.target == terminal) return error.InvalidLatePlan;
            } else if ((edge.output != 1 and edge.output != 2) or edge.target != terminal)
                return error.InvalidLatePlan;
        }
    }
    return @ptrCast(plan);
}

pub const Late = struct {
    pub const Letter = enum(u16) { a, b };

    plan: *const LatePlan,
    cut: run.Cut,

    pub fn initial(plan: *const LatePlan) Late {
        return .{ .plan = plan, .cut = .{ .identity = plan.checked().identity(), .class = 0 } };
    }

    fn advance(self: *Late, action: u16) !u32 {
        const result = try run.step(self.plan.checked(), self.cut, action);
        if (result.output == 3) return error.Finished;
        self.cut = result.cut;
        return result.output;
    }

    pub fn push(self: *Late, letter: Letter) !void {
        _ = try self.advance(@backingInt(letter));
    }

    pub fn finish(self: *Late, ordinal: u16) !bool {
        if (ordinal >= self.plan.checked().machine().action_count - 2) return error.InvalidSelector;
        return try self.advance(2 + ordinal) == 2;
    }

    pub fn freeze(self: Late, out: []u8) ![]const u8 {
        return run.freeze(self.plan.checked(), self.cut, out);
    }

    pub fn restore(plan: *const LatePlan, bytes: []const u8) !Late {
        return .{ .plan = plan, .cut = try run.restore(plan.checked(), bytes) };
    }
};
