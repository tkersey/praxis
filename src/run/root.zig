const check = @import("check");
const d = @import("praxis_data");
const Plan = check.CheckedPlan;

pub const Entry = struct {
    identity: check.Identity,
    class: u32,
};

pub const Cut = struct {
    identity: check.Identity,
    class: u32,
};

pub const Step = struct {
    cut: Cut,
    output: u32,
};

pub fn enter(plan: *const Plan, entry: Entry) !Cut {
    const cut = Cut{ .identity = entry.identity, .class = entry.class };
    _ = try view(plan, cut);
    return cut;
}

pub fn view(plan: *const Plan, cut: Cut) !d.State {
    if (!cut.identity.eql(plan.identity())) return error.WrongPlan;
    const states = plan.machine().states;
    if (cut.class >= states.len) return error.InvalidClass;
    return states[cut.class];
}

pub fn step(plan: *const Plan, cut: Cut, action: u16) !Step {
    _ = try view(plan, cut);
    const table = plan.machine();
    if (action >= table.action_count) return error.InvalidAction;
    const edge = table.edges[@as(usize, cut.class) * table.action_count + action];
    return .{ .cut = .{ .identity = cut.identity, .class = edge.target }, .output = edge.output };
}

pub const cut_size = check.CutImage.size;

pub fn freeze(plan: *const Plan, cut: Cut, out: []u8) ![]const u8 {
    const state = try view(plan, cut);
    const image = check.CutImage{ .id = cut.identity, .phase = state.sort, .class = cut.class };
    return image.write(out);
}

pub fn restore(plan: *const Plan, bytes: []const u8) !Cut {
    const image = try check.CutImage.parse(bytes);
    const cut = Cut{ .identity = image.id, .class = image.class };
    const state = try view(plan, cut);
    if (image.phase != state.sort) return error.WrongPhase;
    return cut;
}

pub const context = @import("context.zig");
pub const word = @import("word.zig");
