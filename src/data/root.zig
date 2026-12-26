pub const catalog = @import("catalog.zig");
pub const State = struct { sort: u16, view: u32 };
pub const Edge = struct { output: u32, target: u32 };
pub const Machine = struct {
    action_count: u16,
    states: []const State,
    edges: []const Edge,
    pub fn transition(self: Machine, state: u32, action: u16) error{ InvalidState, InvalidAction, InvalidMachine }!Edge {
        if (state >= self.states.len) return error.InvalidState;
        if (action >= self.action_count) return error.InvalidAction;
        const index = @as(u64, state) * self.action_count + action;
        if (index >= self.edges.len) return error.InvalidMachine;
        const edge = self.edges[@intCast(index)];
        if (edge.target >= self.states.len) return error.InvalidMachine;
        return edge;
    }
};
