const std = @import("std");

pub const Error = error{
    EmptyDomain,
    InvalidMove,
    DuplicateView,
    InvalidBranch,
    InvalidProgram,
    InvalidObservation,
    InvalidProbe,
    DomainOverflow,
    InsufficientSpace,
};

pub const Actor = enum(u32) { _ };
pub const History = enum(u32) { _ };
pub const MoveId = enum(u32) { _ };
pub const NodeId = enum(u32) { _ };

pub const Move = struct {
    actor: Actor,
    history: History,
    actions: u8,
    committed: ?u8 = null,
};

pub const Node = union(enum) {
    success,
    failure,
    unresolved,
    all: []const NodeId,
    choose: struct { move: MoveId, children: []const NodeId },
};

pub const Verdict = enum { success, failure, unresolved };
pub const Binding = struct { action: u8, reached: bool = false };
pub const Evidence = struct { verdict: Verdict, reached: bool = false };

pub const Workspace = struct {
    bindings: []Binding,
    nodes: []Evidence,
};

pub const Local = struct {
    history: History,
    action: u8,

    fn before(_: void, a: Local, b: Local) bool {
        return @backingInt(a.history) < @backingInt(b.history);
    }
};

pub const Status = enum { exhausted, partial, exact };

pub const Search = struct {
    total: u64,
    checked: []const Verdict,

    pub fn status(self: Search) Status {
        if (self.checked.len == 0) return .exhausted;
        if (self.checked.len < self.total) return .partial;
        for (self.checked) |verdict| if (verdict == .unresolved) return .partial;
        return .exact;
    }
};

pub const Game = struct {
    moves: []const Move,
    nodes: []const Node,

    pub fn domain(self: Game) Error!u64 {
        if (self.nodes.len == 0) return error.EmptyDomain;
        var count: u64 = 1;
        for (self.moves, 0..) |move, i| {
            if (move.actions == 0) return error.InvalidMove;
            for (self.moves[0..i]) |other| {
                if (move.actor == other.actor and move.history == other.history) return error.DuplicateView;
            }
            if (move.committed) |action| {
                if (action >= move.actions) return error.InvalidMove;
            } else {
                count = std.math.mul(u64, count, move.actions) catch return error.DomainOverflow;
            }
        }
        for (self.nodes, 0..) |node, i| {
            const children = switch (node) {
                .success, .failure, .unresolved => continue,
                .all => |children| children,
                .choose => |choice| blk: {
                    const id = @backingInt(choice.move);
                    if (id >= self.moves.len) return error.InvalidMove;
                    if (choice.children.len != self.moves[id].actions) return error.InvalidBranch;
                    break :blk choice.children;
                },
            };
            if (children.len == 0) return error.EmptyDomain;
            for (children) |child| if (@backingInt(child) >= i) return error.InvalidBranch;
        }
        return count;
    }

    fn prepare(self: Game, work: Workspace) Error!u64 {
        const total = try self.domain();
        if (work.bindings.len < self.moves.len or work.nodes.len < self.nodes.len) {
            return error.InsufficientSpace;
        }
        return total;
    }

    fn evaluate(self: Game, index: u64, work: Workspace) Verdict {
        var remaining = index;
        for (self.moves, 0..) |move, i| {
            const action = move.committed orelse blk: {
                const action: u8 = @intCast(remaining % move.actions);
                remaining /= move.actions;
                break :blk action;
            };
            work.bindings[i] = .{ .action = action };
        }
        for (self.nodes, 0..) |node, i| {
            work.nodes[i] = .{ .verdict = switch (node) {
                .success => .success,
                .failure => .failure,
                .unresolved => .unresolved,
                .choose => |choice| blk: {
                    const action = work.bindings[@backingInt(choice.move)].action;
                    break :blk work.nodes[@backingInt(choice.children[action])].verdict;
                },
                .all => |branches| blk: {
                    var result: Verdict = .success;
                    for (branches) |child| switch (work.nodes[@backingInt(child)].verdict) {
                        .failure => break :blk .failure,
                        .unresolved => result = .unresolved,
                        .success => {},
                    };
                    break :blk result;
                },
            } };
        }
        return work.nodes[self.nodes.len - 1].verdict;
    }

    pub fn enumerate(self: Game, work: Workspace, results: []Verdict) Error!Search {
        const total = try self.prepare(work);
        const prefix = results[0..@min(results.len, total)];
        for (prefix, 0..) |*verdict, index| verdict.* = self.evaluate(index, work);
        return .{ .total = total, .checked = prefix };
    }

    pub fn inspect(self: Game, index: u64, work: Workspace) Error!Verdict {
        if (index >= try self.prepare(work)) return error.InvalidProgram;
        const verdict = self.evaluate(index, work);
        var i = self.nodes.len;
        work.nodes[i - 1].reached = true;
        while (i > 0) {
            i -= 1;
            if (!work.nodes[i].reached) continue;
            switch (self.nodes[i]) {
                .success, .failure, .unresolved => {},
                .all => |children| for (children) |child| {
                    work.nodes[@backingInt(child)].reached = true;
                },
                .choose => |choice| {
                    const binding = &work.bindings[@backingInt(choice.move)];
                    binding.reached = true;
                    work.nodes[@backingInt(choice.children[binding.action])].reached = true;
                },
            }
        }
        return verdict;
    }

    pub fn project(self: Game, index: u64, actor: Actor, work: Workspace, out: []Local) Error![]const Local {
        _ = try self.inspect(index, work);
        var n: usize = 0;
        for (self.moves, 0..) |move, i| {
            const binding = work.bindings[i];
            if (move.actor != actor or !binding.reached) continue;
            if (n == out.len) return error.InsufficientSpace;
            out[n] = .{ .history = move.history, .action = binding.action };
            n += 1;
        }
        std.mem.sort(Local, out[0..n], {}, Local.before);
        return out[0..n];
    }
};

pub const Decision = union(enum) { menu: u64, conflict: u64 };
pub const Goal = enum { one, full_menu };
pub const Probe = struct {
    outcomes: []const u64,
    price: u32,

    fn useful(self: Probe, worlds: u64, ceiling: u64) bool {
        if (self.price > ceiling) return false;
        for (self.outcomes) |answer| if (answer & worlds == worlds) return false;
        return true;
    }
};

pub const Alternative = struct {
    probes: u64,
    cost: u64,

    fn before(_: void, a: Alternative, b: Alternative) bool {
        return a.cost < b.cost or (a.cost == b.cost and a.probes < b.probes);
    }
};

pub const Plans = struct {
    alternatives: []const Alternative,
    checked: u64,
    total: u64,
    visited: u64 = 0,

    pub fn status(self: Plans) Status {
        if (self.checked == 0) return .exhausted;
        return if (self.checked < self.total) .partial else .exact;
    }
};

pub const Step = union(enum) {
    impossible,
    menu: u64,
    probe: struct { index: u6, cost: u64 },

    fn cost(self: Step) ?u64 {
        return switch (self) {
            .impossible => null,
            .menu => 0,
            .probe => |probe| probe.cost,
        };
    }
};

fn bit(i: usize) u64 {
    return @as(u64, 1) << @intCast(i);
}

pub const Policy = struct {
    active: u64,
    steps: []const Step,

    pub fn requiredSteps(active: u64) Error!usize {
        if (active == 0) return error.InvalidObservation;
        const count = @popCount(active);
        if (count >= @bitSizeOf(usize)) return error.DomainOverflow;
        return @as(usize, 1) << @intCast(count);
    }

    fn index(active: u64, worlds: u64) usize {
        if (active & (active +% 1) == 0) return @intCast(worlds);
        var slot: usize = 0;
        var rest = worlds;
        while (rest != 0) : (rest &= rest - 1) {
            const lower = bit(@ctz(rest)) - 1;
            slot |= @as(usize, 1) << @intCast(@popCount(active & lower));
        }
        return slot;
    }

    pub fn lookup(self: Policy, worlds: u64) Error!Step {
        if (worlds == 0 or worlds & ~self.active != 0) return error.InvalidObservation;
        if (self.steps.len < try requiredSteps(self.active)) return error.InsufficientSpace;
        return self.steps[index(self.active, worlds)];
    }
};

pub const Observation = struct {
    allowed: []const u64,
    goal: Goal,

    fn mask(self: Observation) Error!u64 {
        if (self.allowed.len == 0) return error.EmptyDomain;
        if (self.allowed.len > 64) return error.DomainOverflow;
        return if (self.allowed.len == 64) std.math.maxInt(u64) else bit(self.allowed.len) - 1;
    }

    fn menu(self: Observation, worlds: u64) u64 {
        var result = self.allowed[@ctz(worlds)];
        var rest = worlds & (worlds - 1);
        while (rest != 0) : (rest &= rest - 1) {
            const next = self.allowed[@ctz(rest)];
            if (self.goal == .full_menu and next != result) return 0;
            result &= next;
        }
        return result;
    }

    pub fn decide(self: Observation, worlds: u64) Error!Decision {
        if (worlds == 0 or worlds & ~try self.mask() != 0) return error.InvalidObservation;
        const actions = self.menu(worlds);
        if (actions != 0) return .{ .menu = actions };
        var conflict = worlds;
        var rest = worlds;
        while (rest != 0) : (rest &= rest - 1) {
            const smaller = conflict & ~bit(@ctz(rest));
            if (smaller != 0 and self.menu(smaller) == 0) conflict = smaller;
        }
        return .{ .conflict = conflict };
    }

    const Layout = enum { by_mask, compact };
    const Table = struct {
        active: u64,
        steps: []Step,
        layout: Layout,

        fn entry(self: Table, worlds: u64) *Step {
            const slot: usize = switch (self.layout) {
                .by_mask => @intCast(worlds),
                .compact => Policy.index(self.active, worlds),
            };
            return &self.steps[slot];
        }
    };

    fn prepare(
        self: Observation,
        worlds: u64,
        probes: []const Probe,
        steps: []Step,
        layout: Layout,
    ) Error!Table {
        const all = try self.mask();
        if (worlds == 0 or worlds & ~all != 0) return error.InvalidObservation;
        if (probes.len >= 64) return error.DomainOverflow;
        const len: usize = switch (layout) {
            .by_mask => if (worlds >= std.math.maxInt(usize))
                return error.DomainOverflow
            else
                @intCast(worlds + 1),
            .compact => try Policy.requiredSteps(worlds),
        };
        if (steps.len < len) return error.InsufficientSpace;
        for (probes) |probe| {
            var seen: u64 = 0;
            for (probe.outcomes) |outcome| {
                if (outcome == 0) return error.InvalidProbe;
                seen |= outcome;
            }
            if (seen & ~all != 0 or seen & worlds != worlds) return error.InvalidProbe;
        }
        return .{ .active = worlds, .steps = steps[0..len], .layout = layout };
    }

    fn solve(self: Observation, probes: []const Probe, selected: u64, table: Table) Step {
        @memset(table.steps, .impossible);
        var worlds: u64 = 0;
        while (worlds != table.active) {
            worlds = (worlds -% table.active) & table.active;
            const entry = table.entry(worlds);
            const actions = self.menu(worlds);
            if (actions != 0) {
                entry.* = .{ .menu = actions };
                continue;
            }
            candidate: for (probes, 0..) |probe, index| {
                if (selected & bit(index) == 0) continue;
                var worst: u64 = 0;
                for (probe.outcomes) |answer| {
                    const child = answer & worlds;
                    if (child == 0) continue;
                    if (child == worlds) continue :candidate;
                    worst = @max(worst, table.entry(child).cost() orelse continue :candidate);
                }
                const price = worst + probe.price;
                if (entry.cost()) |best| if (best <= price) continue;
                entry.* = .{ .probe = .{ .index = @intCast(index), .cost = price } };
            }
        }
        return table.steps[table.steps.len - 1];
    }

    pub fn derive(self: Observation, worlds: u64, probes: []const Probe, selected: u64, steps: []Step) Error!Step {
        const table = try self.prepare(worlds, probes, steps, .by_mask);
        if (selected >= bit(probes.len)) return error.InvalidProbe;
        return self.solve(probes, selected, table);
    }

    pub fn policy(self: Observation, worlds: u64, probes: []const Probe, selected: u64, scratch: []Step) Error!Policy {
        const table = try self.prepare(worlds, probes, scratch, .compact);
        if (selected >= bit(probes.len)) return error.InvalidProbe;
        _ = self.solve(probes, selected, table);
        return .{ .active = worlds, .steps = table.steps };
    }

    const Planner = struct {
        problem: Observation,
        probes: []const Probe,
        table: Table,
        ceiling: u64,
        output: []Alternative,
        count: usize = 0,
        visited: u64 = 0,

        fn affordable(self: *Planner, selected: u64) ?Alternative {
            self.visited += 1;
            const cost = self.problem.solve(self.probes, selected, self.table).cost() orelse return null;
            if (cost > self.ceiling) return null;
            return .{ .probes = selected, .cost = cost };
        }

        fn block(
            self: *Planner,
            required: u64,
            optional: u64,
            failed: bool,
            known: ?Alternative,
        ) ?u64 {
            var omit: u64 = 0;
            for (self.output[0..self.count]) |prior| {
                const missing = prior.probes & ~required;
                if (missing == 0) return null;
                if (missing & ~optional != 0) continue;
                if (std.math.isPowerOfTwo(missing)) {
                    const keep = known != null and known.?.probes & missing == 0;
                    return self.block(required, optional ^ missing, failed, if (keep) known else null);
                }
                omit = bit(@ctz(missing));
            }
            if (failed and optional == 0) return null;
            const upper = required | (optional ^ omit);
            const witness = known orelse self.affordable(upper) orelse {
                if (omit == 0) return null;
                return self.block(required | omit, optional ^ omit, false, null);
            };
            if (!failed) {
                const first = if (witness.probes == required) witness else self.affordable(required);
                if (first) |choice| {
                    if (self.count == self.output.len) return required;
                    self.output[self.count] = choice;
                    self.count += 1;
                    return null;
                }
            }
            const high = std.math.floorPowerOfTwo(u64, optional);
            const rest = optional ^ high;
            const left = witness.probes & high == 0;
            return self.block(required, rest, true, if (left) witness else null) orelse
                self.block(required | high, rest, false, if (left) null else witness);
        }
    };

    pub fn plans(
        self: Observation,
        worlds: u64,
        probes: []const Probe,
        ceiling: u64,
        max_sets: u64,
        scratch: []Step,
        output: []Alternative,
    ) Error!Plans {
        const table = try self.prepare(worlds, probes, scratch, .compact);
        const total = bit(probes.len);
        const limit = @min(total, max_sets);
        var available: u64 = 0;
        for (probes, 0..) |probe, i| {
            if (probe.useful(worlds, ceiling)) available |= bit(i);
        }
        var planner = Planner{
            .problem = self,
            .probes = probes,
            .table = table,
            .ceiling = ceiling,
            .output = output,
        };
        var selected: u64 = 0;
        while (selected < limit) {
            const aligned = @max(1, selected & -%selected);
            const width = @min(aligned, std.math.floorPowerOfTwo(u64, limit - selected));
            if (selected & ~available == 0) {
                if (planner.block(selected, (width - 1) & available, false, null)) |blocked| {
                    selected = blocked;
                    break;
                }
            }
            selected += width;
        }
        const choices = output[0..planner.count];
        std.mem.sort(Alternative, choices, {}, Alternative.before);
        return .{ .alternatives = choices, .checked = selected, .total = total, .visited = planner.visited };
    }
};
