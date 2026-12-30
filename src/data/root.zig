pub const catalog = @import("catalog.zig");
pub const State = struct { sort: u16, view: u32 };
pub const Edge = struct { output: u32, target: u32 };
pub const Machine = struct {
    action_count: u16,
    states: []const State,
    edges: []const Edge,
    pub fn transition(
        self: Machine,
        state: u32,
        action: u16,
    ) error{ InvalidState, InvalidAction, InvalidMachine }!Edge {
        if (state >= self.states.len) return error.InvalidState;
        if (action >= self.action_count) return error.InvalidAction;
        const index = @as(u64, state) * self.action_count + action;
        if (index >= self.edges.len) return error.InvalidMachine;
        const edge = self.edges[@intCast(index)];
        if (edge.target >= self.states.len) return error.InvalidMachine;
        return edge;
    }
};

const std = @import("std");
pub const DerivationLimits = struct {
    max_states: usize = 1 << 20,
    max_edges: usize = 1 << 24,
    max_work: u64 = 1 << 32,
    max_frontier_bytes: usize = 64 << 20,
    max_proof_bytes: usize = 64 << 20,
    max_pairs: usize = 1 << 20,
    expired: ?*const std.atomic.Value(bool) = null,

    /// Interrupt long, already charged scans without charging twice.
    pub fn pollScan(self: *DerivationLimits, index: usize) error{Exhausted}!void {
        if (index % 256 == 0) try self.charge(0);
    }

    pub fn charge(self: *DerivationLimits, cost: u64) error{Exhausted}!void {
        if (self.expired) |signal| if (signal.load(.monotonic)) return error.Exhausted;
        if (self.max_work < cost) return error.Exhausted;
        self.max_work -= cost;
    }
};
pub const context = @import("context.zig");
pub const envelope = @import("envelope.zig");
pub const literal = @import("literal.zig");
pub const literal_reader = @import("literal_reader.zig");
pub const trial_cut = @import("trial_cut.zig");
