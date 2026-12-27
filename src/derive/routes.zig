const d = @import("praxis_data");
const Codec = @import("law").context.Codec;
const s = @import("strategy.zig");
const Decision = d.context.Decision;
const Route = d.context.Route;
const Limits = d.DerivationLimits;

const Scratch = struct {
    moves: [4]s.Move,
    nodes: [7]s.Node,
    bindings: [4]s.Binding,
    evidence: [7]s.Evidence,
    programs: [16]s.Verdict,
    local: [4]s.Local,
    worlds: [4]s.NodeId,
};

/// All four worlds are required. Branches with the same local view point to
/// one move, so even mutually exclusive worlds share a binding.
fn project(proto: Codec, actor: Decision.Actor, disclose: bool, limits: *Limits) !?Decision {
    const count: usize = if (disclose) 4 else 2;
    const actor_id: s.Actor = @fromBackingInt(@backingInt(actor));
    var scratch: Scratch = undefined;
    const moves = scratch.moves[0..count];
    for (moves, 0..) |*move, i| move.* = .{
        .actor = actor_id,
        .history = @fromBackingInt(@intCast(i)),
        .actions = 2,
    };
    const nodes = &scratch.nodes;
    nodes[0] = .success;
    nodes[1] = .failure;
    const zero = [_]s.NodeId{ @fromBackingInt(0), @fromBackingInt(1) };
    const one = [_]s.NodeId{ @fromBackingInt(1), @fromBackingInt(0) };
    var beliefs: [4]u4 = @splat(0);
    for (&scratch.worlds, 0..) |*id, world| {
        const f: u1 = @intCast(world / 2);
        const site: u1 = @truncate(world);
        const own: usize = if (actor == .source) f else site;
        const other = if (actor == .source) site else f;
        const view = if (disclose) 2 * own + other else own;
        beliefs[view] |= @as(u4, 1) << @intCast(world);
        nodes[2 + world] = .{ .choose = .{
            .move = @fromBackingInt(@intCast(view)),
            .children = if (proto.required(f, site) == 0) &zero else &one,
        } };
        id.* = @fromBackingInt(@intCast(2 + world));
    }
    nodes[6] = .{ .all = &scratch.worlds };
    const game = s.Game{ .moves = moves, .nodes = nodes };
    const work = s.Workspace{ .bindings = &scratch.bindings, .nodes = &scratch.evidence };
    const candidates = try game.domain();
    try limits.charge((candidates + 1) * (count + nodes.len + 12));
    const search = try game.enumerate(work, &scratch.programs);
    if (search.status() != .exact) return error.Exhausted;
    for (search.checked, 0..) |verdict, index| {
        if (verdict != .success) continue;
        const rows = try game.project(index, actor_id, work, &scratch.local);
        if (rows.len != count) return error.InvalidProjection;
        var result = Decision{
            .actor = actor,
            .disclosed = disclose,
            .lanes = @splat(0),
            .beliefs = beliefs,
        };
        for (rows) |row| result.lanes[@backingInt(row.history)] = @intCast(row.action);
        return result;
    }
    return null;
}

fn offer(
    menu: *d.context.Menu,
    first: Route.First,
    grants: u3,
    cost: u16,
    accepted: Decision,
    denial: ?Route,
) void {
    var route = Route{
        .first = first,
        .initial_cost = cost,
        .need = .{ .grants = grants, .credits = cost },
        .accept = accepted,
    };
    if (denial) |fallback| {
        route.need.grants |= fallback.need.grants;
        route.need.credits += fallback.need.credits;
        route.denied = fallback.accept;
    }
    menu.entries[menu.len] = route;
    menu.len += 1;
}

pub fn build(proto: Codec, limits: *Limits) !d.context.Routes {
    if (!proto.public_lane) return error.UnpermittedReceipt;
    if (limits.max_states < 7 or
        limits.max_edges < 12 or
        limits.max_frontier_bytes < @sizeOf(Scratch))
    {
        return error.Exhausted;
    }
    try limits.charge(1);
    var direct = d.context.Menu{};
    if (try project(proto, .source, false, limits)) |decision|
        offer(&direct, .local, 0, 0, decision, null);
    if (proto.delegate) {
        if (try project(proto, .site, false, limits)) |decision|
            offer(&direct, .delegate, 4, proto.delegate_cost, decision, null);
        if (proto.send) {
            if (try project(proto, .site, true, limits)) |decision|
                offer(&direct, .send, 6, proto.delegate_cost, decision, null);
        }
    }

    // A charged denial opens a continuation without revealing the site bit.
    var menu = d.context.Menu{};
    if (proto.read != .absent) {
        if (try project(proto, .source, true, limits)) |decision| {
            if (proto.read == .reliable) {
                offer(&menu, .read, 1, proto.read_cost, decision, null);
            } else {
                for (direct.items()) |fallback| {
                    offer(&menu, .read, 1, proto.read_cost, decision, fallback);
                }
            }
        }
    }
    if (proto.read != .try_first) {
        @memcpy(menu.entries[menu.len..][0..direct.len], direct.items());
        menu.len += direct.len;
    }
    try limits.charge(menu.len);
    return .{ .programs = menu };
}
