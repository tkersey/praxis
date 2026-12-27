const std = @import("std");
const p = @import("praxis");
const oracle = @import("oracle").coordination;
const d = p.data.context;
const Codec = p.law.context.Codec;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

fn replay(decision: d.Decision, chooser: oracle.Chooser, disclosed: bool, lanes: u4) !void {
    try equal(chooser == .source, decision.actor == .source);
    try equal(disclosed, decision.disclosed);
    try expect(oracle.functions(chooser, disclosed) & (@as(u16, 1) << lanes) != 0);
    for (0..4) |world| {
        const f: u1 = @intCast(world / 2);
        const site: u1 = @intCast(world % 2);
        const own = if (chooser == .source) f else site;
        const other = if (chooser == .source) site else f;
        const expected: u1 = @truncate(lanes >> @intCast(world));
        const revealed = if (disclosed) other else null;
        try equal(expected, try decision.choose(own, revealed));
        var belief: u4 = 0;
        for (0..4) |candidate| {
            const same = if (chooser == .source) candidate / 2 == f else candidate % 2 == site;
            if (same and (!disclosed or candidate == world)) {
                belief |= @as(u4, 1) << @intCast(candidate);
            }
        }
        try equal(belief, try decision.belief(own, revealed));
    }
}

fn covers(have: d.Bundle, need: d.Bundle) bool {
    return have.grants & need.grants == need.grants and have.credits >= need.credits;
}

fn twoBits(proto: Codec, lanes: u4) !void {
    for (std.enums.values(oracle.Chooser)) |actor| {
        try equal(0, oracle.functions(actor, false) & (@as(u16, 1) << lanes));
    }
    var limits = p.data.DerivationLimits{};
    const plan = try p.compiler.context.compileRoutes(proto, &limits);
    const direct = d.Bundle{ .grants = 6, .credits = proto.delegate_cost };
    const fallback = @as(u32, proto.read_cost) + proto.delegate_cost;
    const attempt = if (proto.read == .reliable)
        d.Bundle{ .grants = 1, .credits = proto.read_cost }
    else
        d.Bundle{ .grants = 7, .credits = fallback };

    const minima = plan.minima();
    var minimal_reads: usize = 0;
    var minimal_sends: usize = 0;
    for (minima.items()) |need| {
        if (std.meta.eql(need, direct)) {
            minimal_sends += 1;
        } else {
            try equal(attempt, need);
            minimal_reads += 1;
        }
    }
    try equal(@intFromBool(proto.read != .may_deny), minimal_reads);
    try equal(@intFromBool(proto.read != .try_first), minimal_sends);

    for (0..8) |g| for (0..fallback + 1) |c| {
        errdefer std.debug.print(
            "mode {s}, grants {d}, credits {d}\n",
            .{ @tagName(proto.read), g, c },
        );
        const have = d.Bundle{ .grants = @intCast(g), .credits = @intCast(c) };
        const menu = plan.offers(have);
        var reads: usize = 0;
        var sends: usize = 0;
        for (menu.items()) |route| {
            try expect(covers(have, route.need));
            switch (route.first) {
                .read => {
                    reads += 1;
                    try equal(attempt, route.need);
                    try equal(proto.read_cost, try route.charge(false));
                    try replay(route.accept, .source, true, lanes);
                    if (proto.read == .reliable) {
                        try expect(route.denied == null);
                    } else {
                        const denial = route.denied orelse return error.UncoveredDenial;
                        try equal(fallback, try route.charge(true));
                        try replay(denial, .site, true, lanes);
                    }
                },
                .send => {
                    sends += 1;
                    try equal(direct, route.need);
                    try equal(proto.delegate_cost, try route.charge(false));
                    try expect(route.denied == null);
                    try replay(route.accept, .site, true, lanes);
                },
                .local, .delegate => return error.HiddenBitRequired,
            }
        }
        try equal(@intFromBool(covers(have, attempt)), reads);
        try equal(@intFromBool(proto.read != .try_first and covers(have, direct)), sends);
    };
}

test "§11.5 96 acquisition cases preserve all affordable first moves and every charged outcome" {
    var proto = Codec{
        .lane = .different,
        .read = .reliable,
        .read_cost = 1,
        .delegate_cost = 2,
        .public_lane = true,
    };
    try twoBits(proto, oracle.correct);
    proto.read = .may_deny;
    try twoBits(proto, oracle.correct);
    proto.read = .try_first;
    try twoBits(proto, oracle.correct);
}

test "§11.5 changing the truth table and prices changes both chooser programs and denial costs" {
    var proto = Codec{
        .lane = .same,
        .read = .may_deny,
        .read_cost = 4,
        .delegate_cost = 3,
        .public_lane = true,
    };
    try twoBits(proto, ~oracle.correct);
    proto.read = .reliable;
    try twoBits(proto, ~oracle.correct);
    proto.read = .try_first;
    try twoBits(proto, ~oracle.correct);
    proto.lane = .both;
    try twoBits(proto, 0b1000);
}

test "§11.5 private observations can suffice at one chooser without any disclosure" {
    var limits = p.data.DerivationLimits{};
    var proto = Codec{
        .lane = .source,
        .read = .absent,
        .send = false,
        .delegate = false,
        .read_cost = 1,
        .delegate_cost = 3,
        .public_lane = true,
    };
    const local = try p.compiler.context.compileRoutes(proto, &limits);
    const free = d.Bundle{ .grants = 0, .credits = 0 };
    const source_menu = local.offers(free);
    try equal(1, source_menu.items().len);
    const source = source_menu.items()[0];
    try equal(.local, source.first);
    try equal(free, source.need);
    try equal(0, try source.charge(false));
    try expect(source.denied == null);
    try replay(source.accept, .source, false, 0b1100);

    proto.lane = .site;
    proto.delegate = true;
    const delegated = try p.compiler.context.compileRoutes(proto, &limits);
    const need = d.Bundle{ .grants = 4, .credits = 3 };
    const site_menu = delegated.offers(need);
    try equal(1, site_menu.items().len);
    const site = site_menu.items()[0];
    try equal(.delegate, site.first);
    try equal(need, site.need);
    try equal(3, try site.charge(false));
    try expect(site.denied == null);
    try replay(site.accept, .site, false, 0b1010);
    const unauthorized = delegated.offers(.{ .grants = 3, .credits = 3 });
    try equal(0, unauthorized.items().len);

    proto.lane = .different;
    const hidden = try p.compiler.context.compileRoutes(proto, &limits);
    const menu = hidden.offers(.{ .grants = 7, .credits = 8 });
    try equal(0, menu.items().len);
    const minima = hidden.minima();
    try equal(0, minima.items().len);
}

test "§11.5 exhaustion differs from an impossible goal and does not invalidate a plan" {
    const reject = std.testing.expectError;
    const compile = p.compiler.context.compileRoutes;
    var limits = p.data.DerivationLimits{};
    try reject(error.UnpermittedReceipt, compile(.{ .public_lane = false }, &limits));
    const initial = limits.max_work;
    const proto = Codec{ .public_lane = true, .read = .may_deny };
    const plan = try compile(proto, &limits);
    const exact = initial - limits.max_work;
    var tight = p.data.DerivationLimits{ .max_work = exact - 1 };
    try reject(error.Exhausted, compile(proto, &tight));
    inline for (.{ "max_states", "max_edges", "max_frontier_bytes" }) |field| {
        var empty = p.data.DerivationLimits{};
        @field(empty, field) = 0;
        try reject(error.Exhausted, compile(proto, &empty));
    }
    var expired = std.atomic.Value(bool).init(true);
    limits.expired = &expired;
    try reject(error.Exhausted, compile(proto, &limits));
    tight.max_work = exact;
    _ = try compile(proto, &tight);
    try equal(0, tight.max_work);
    const both = plan.offers(.{ .grants = 7, .credits = 3 });
    try equal(2, both.items().len);
    for (both.items()) |route| {
        try reject(error.InvalidObservation, route.accept.choose(0, null));
        try reject(error.InvalidObservation, route.accept.belief(1, null));
        if (route.first == .send) try reject(error.UnexpectedDenial, route.charge(true));
    }
}

test "§11.5 denial preserves every viable continuation even at zero cost" {
    try expect(!@hasDecl(d.Menu, "append"));
    try expect(!@hasDecl(d.Minima, "append"));
    var limits = p.data.DerivationLimits{};
    const proto = Codec{
        .public_lane = true,
        .lane = .site,
        .read = .may_deny,
        .read_cost = 0,
        .delegate_cost = 0,
    };
    const plan = try p.compiler.context.compileRoutes(proto, &limits);
    const menu = plan.offers(.{ .grants = 7, .credits = 0 });
    var plans: u8 = 0;
    for (menu.items()) |route| {
        try equal(0, try route.charge(false));
        plans |= @as(u8, 1) << route.need.grants;
        if (route.first == .read) {
            try equal(0, try route.charge(true));
            const denial = route.denied.?;
            try replay(denial, .site, route.need.grants & 2 != 0, 0b1010);
            if (!denial.disclosed) {
                try std.testing.expectError(error.InvalidObservation, denial.choose(1, 1));
            }
        }
    }
    try equal(0xf0, plans);
    const minima = plan.minima();
    try equal(1, minima.items().len);
    try equal(d.Bundle{ .grants = 4, .credits = 0 }, minima.items()[0]);
}

test "§11.5 the denial path may require more than either individual price can represent" {
    const max = std.math.maxInt(u16);
    var limits = p.data.DerivationLimits{};
    const plan = try p.compiler.context.compileRoutes(.{
        .public_lane = true,
        .read = .try_first,
        .read_cost = max,
        .delegate_cost = max,
    }, &limits);
    const full = plan.offers(.{ .grants = 7, .credits = 2 * max });
    const short = plan.offers(.{ .grants = 7, .credits = 2 * max - 1 });
    try equal(0, short.items().len);
    try equal(1, full.items().len);
    try equal(2 * max, try full.items()[0].charge(true));
    try equal(max, try full.items()[0].charge(false));
}
