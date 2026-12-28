const std = @import("std");
const d = @import("praxis_data");
const check = @import("check");
const derive = @import("derive");
const Round = @import("law").context.Round;
const Limits = d.DerivationLimits;
const Role = enum(u8) { a, b, delivery };

const Program = struct {
    states: [7]d.State = undefined,
    edges: [28]d.Edge = undefined,
    count: usize = 0,

    fn row(self: *Program, sort: u16) u32 {
        const index: u32 = @intCast(self.count);
        self.states[index] = .{ .sort = sort, .view = 0 };
        @memset(self.actions(index), .{ .output = 2, .target = index });
        self.count += 1;
        return index;
    }

    fn actions(self: *Program, index: u32) *[4]d.Edge {
        return self.edges[4 * index ..][0..4];
    }
};

pub const Image = struct {
    trusted: check.Identity,
    len: usize,
    storage: [100 + 7 * (6 + 4 * 8)]u8,

    pub fn bytes(self: *const Image) []const u8 {
        return self.storage[0..self.len];
    }
};

pub const Pair = struct { a: Image, b: Image, delivery: ?Image };

fn issue(
    source: Round,
    policy: u8,
    role: Role,
    local: d.context.LocalChoice,
    limits: *Limits,
) !Image {
    var program = Program{};
    const start = program.row(0);
    var told: [2]?u32 = @splat(null);
    for (local.actions, 0..) |answer, view| {
        const value = answer orelse continue;
        const own = if (local.disclosed) view / 2 else view;
        var parent = start;
        if (local.disclosed) {
            program.actions(start)[own].output = if (role == .delivery) 4 else 3;
            const x = view % 2;
            if (told[x] == null) {
                told[x] = program.row(1);
                program.actions(start)[2 + x] = .{ .output = 4, .target = told[x].? };
            }
            parent = told[x].?;
        }
        if (role == .delivery) {
            program.actions(parent)[own].output = 4;
            continue;
        }
        const done = program.row(2);
        const reply = d.Edge{ .output = value, .target = done };
        program.actions(parent)[own] = reply;
        program.actions(done)[own] = reply;
        if (role == .b and source.disclosure == .late) {
            for (program.actions(done)[2..]) |*edge| edge.output = 4;
        }
    }
    const machine = d.Machine{
        .states = program.states[0..program.count],
        .edges = program.edges[0 .. 4 * program.count],
        .action_count = 4,
    };
    if (machine.states.len > limits.max_states or machine.edges.len > limits.max_edges)
        return error.Exhausted;
    try limits.charge(2 * machine.states.len + 4 * machine.edges.len);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("Praxis/PrivateRound/1\x00");
    hash.update(&.{
        source.worlds,
        source.target,
        @backingInt(source.disclosure),
        policy,
        @backingInt(role),
    });
    const binding = hash.finalResult();
    var image: Image = undefined;
    image.storage = @splat(0);
    const bytes = try check.encodeInto(machine, binding, &image.storage);
    image.len = bytes.len;
    image.trusted = try check.identity(machine, binding);
    return image;
}

pub fn build(source: Round, index: u8, limits: *Limits) !Pair {
    if (@sizeOf(Program) > limits.max_frontier_bytes) return error.Exhausted;
    const selected = try derive.round.programs(source, index, limits);
    const pair = Pair{
        .a = try issue(source, index & 3, .a, selected.joint.a, limits),
        .b = try issue(source, index >> 2, .b, selected.recipient, limits),
        .delivery = if (selected.recipient.disclosed)
            try issue(source, index, .delivery, selected.joint.b, limits)
        else
            null,
    };
    try limits.charge(0);
    return pair;
}
