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
pub const Probe = struct { outcomes: []const u64, price: u32 };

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

    fn probeCost(probe: Probe, worlds: u64, table: anytype) ?u64 {
        var worst: u64 = 0;
        for (probe.outcomes) |answer| {
            const child = answer & worlds;
            if (child == 0) continue;
            if (child == worlds) return null;
            worst = @max(worst, table.entry(child).cost() orelse return null);
        }
        return worst + probe.price;
    }

    const Evaluation = struct {
        step: Step,
        choices: u64 = 0,
    };

    fn evaluate(self: Observation, worlds: u64, probes: []const Probe, selected: u64, table: anytype, ceiling: u64) Evaluation {
        const actions = self.menu(worlds);
        if (actions != 0) return .{ .step = .{ .menu = actions } };
        var result = Evaluation{ .step = .impossible };
        var remaining = selected;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const index = @ctz(remaining);
            const price = probeCost(probes[index], worlds, table) orelse continue;
            if (price <= ceiling) result.choices |= bit(index);
            if (result.step.cost()) |best| if (best <= price) continue;
            result.step = .{ .probe = .{ .index = @intCast(index), .cost = price } };
        }
        return result;
    }

    fn solve(self: Observation, probes: []const Probe, selected: u64, table: Table) Step {
        @memset(table.steps, .impossible);
        var worlds: u64 = 0;
        while (worlds != table.active) {
            worlds = (worlds -% table.active) & table.active;
            table.entry(worlds).* = self.evaluate(worlds, probes, selected, table, 0).step;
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
        active: u64,
        cells: []Cell,
        incompatible: [63]u64 = @splat(0),
        substitutes: [63]u64 = @splat(0),
        ceiling: u64,
        output: []Alternative,
        cutoff: u64,
        count: usize = 0,
        visited: u64 = 0,

        const unreachable_cost = std.math.maxInt(u64);
        const Bounds = extern struct {
            required: u64,
            forbidden: u64,
        };
        const Cell = extern union {
            price: extern struct {
                best: u64,
                phase: extern union { group: u64, spent: u64 },
            },
            choices: u64,
            bounds: Bounds,

            fn cost(self: Cell) ?u64 {
                return if (self.price.best == unreachable_cost) null else self.price.best;
            }
        };

        fn entry(self: *Planner, worlds: u64) *Cell {
            return &self.cells[Policy.index(self.active, worlds)];
        }

        const Candidate = struct {
            probes: u64,
            mandatory: u64,
            cost: u64,
        };

        const impossible = std.math.maxInt(u64);
        const terminal = Bounds{ .required = 0, .forbidden = 0 };

        fn indexRefinements(self: *Planner) void {
            const count: usize = @bitSizeOf(u64) - @clz(self.cutoff - 1);
            if (count < 2) return;
            @memset(self.cells, .{ .choices = 0 });
            for (self.probes[0..count], 0..) |probe, i| {
                for (probe.outcomes) |answer| self.entry(answer & self.active).choices |= bit(i);
            }
            var slot = self.cells.len - 1;
            while (slot != 0) : (slot -= 1) {
                const contained = self.cells[slot].choices;
                if (contained == 0) continue;
                var subset = slot;
                while (subset != 0) : (subset &= subset - 1) {
                    self.cells[slot ^ (subset & -%subset)].choices |= contained;
                }
            }
            for (self.probes[0..count], 0..) |probe, i| {
                var coarser = (bit(count) - 1) ^ bit(i);
                var resolves = true;
                for (probe.outcomes) |answer| {
                    const worlds = answer & self.active;
                    if (worlds == 0 or self.problem.menu(worlds) != 0) continue;
                    resolves = false;
                    coarser &= self.entry(worlds).choices;
                }
                while (coarser != 0) : (coarser &= coarser - 1) {
                    const j = @ctz(coarser);
                    if (probe.price > self.probes[j].price) continue;
                    if (!resolves and self.incompatible[j] & bit(i) != 0) self.substitutes[i] |= bit(j);
                    self.incompatible[i] |= bit(j);
                }
            }
            for (0..count) |i| {
                var rest = self.incompatible[i];
                while (rest != 0) : (rest &= rest - 1) self.incompatible[@ctz(rest)] |= bit(i);
            }
        }

        fn priorExclusions(priors: []const Alternative, required: u64, available: u64, blocked: u64) u64 {
            if (priors.len == 0) return blocked;
            const first = priors[0].probes;
            const change = first ^ priors[priors.len - 1].probes;
            const prefix = if (change == 0) first else first & ~((std.math.floorPowerOfTwo(u64, change) << 1) - 1);
            if (prefix & (~available | blocked) != 0) return blocked;
            const missing = prefix & ~required;
            if (@popCount(missing) > 1) return blocked;
            if (change == 0) return if (missing == 0) impossible else blocked | missing;
            const mid = priors.len / 2;
            const left = priorExclusions(priors[0..mid], required, available, blocked);
            if (left == impossible) return impossible;
            return priorExclusions(priors[mid..], required, available, left);
        }

        fn forbidden(self: *Planner, required: u64, available: u64) u64 {
            var result: u64 = 0;
            var rest = required;
            while (rest != 0) : (rest &= rest - 1) result |= self.incompatible[@ctz(rest)];
            if (result & required != 0) return impossible;
            return priorExclusions(self.output[0..self.count], required, available, result);
        }

        fn obligations(self: *Planner, worlds: u64, choices: u64, required: u64, available: u64) Bounds {
            if (choices == 0) return terminal;
            var common = Bounds{ .required = bit(self.probes.len) - 1, .forbidden = impossible };
            var remaining = choices;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const i = @ctz(remaining);
                var need = required | bit(i);
                var excluded: u64 = 0;
                for (self.probes[i].outcomes) |answer| {
                    const child = worlds & answer;
                    if (child == 0) continue;
                    const bounds = self.entry(child).bounds;
                    need |= bounds.required;
                    excluded |= bounds.forbidden;
                }
                excluded |= self.forbidden(need, available);
                if (need & excluded != 0) continue;
                common.required &= need;
                common.forbidden &= excluded;
                if (common.required == required and common.forbidden == 0) break;
            }
            return common;
        }

        fn groupRequirements(self: *Planner, required: u64, available: u64, budget: *usize) u64 {
            if (budget.* == 0) return required;
            budget.* -= 1;
            const blocked = self.forbidden(required, available);
            if (blocked == impossible) return impossible;
            var remaining = available & ~blocked;
            var smallest: u64 = impossible;
            for (self.cells[1..]) |cell| {
                const group = cell.price.phase.group;
                if (group == 0 or group & required != 0) continue;
                const options = group & remaining;
                if (options == 0) return impossible;
                if (@popCount(options) < @popCount(smallest)) smallest = options;
            }
            if (smallest == impossible) return required;
            var common: u64 = impossible;
            while (smallest != 0 and common != required) : (smallest &= smallest - 1) {
                const next = smallest & -%smallest;
                common &= self.groupRequirements(required | next, remaining, budget);
                remaining ^= next;
            }
            return common;
        }

        fn affordable(self: *Planner, fixed: u64, selected: u64) ?Candidate {
            self.visited += 1;
            var worlds: u64 = 0;
            while (worlds != self.active) {
                worlds = (worlds -% self.active) & self.active;
                const result = self.problem.evaluate(worlds, self.probes, selected, self, self.ceiling);
                self.entry(worlds).* = .{ .price = .{
                    .best = result.step.cost() orelse unreachable_cost,
                    .phase = .{ .group = result.choices },
                } };
            }
            const root = self.entry(self.active);
            const cost = root.cost() orelse return null;
            if (cost > self.ceiling) return null;
            var required = fixed;
            if (priorExclusions(self.output[0..self.count], selected, selected, 0) == impossible) {
                var budget = 2 * self.count + 1;
                required = self.groupRequirements(fixed, selected, &budget);
                if (required == impossible) return null;
            }
            for (self.cells[1..]) |*cell| cell.price.phase = .{ .spent = unreachable_cost };
            root.price.phase.spent = 0;
            var live: u64 = 0;
            while (worlds != 0) : (worlds = (worlds - 1) & self.active) {
                const state = self.entry(worlds);
                const spent = state.price.phase.spent;
                state.* = .{ .choices = 0 };
                if (spent == unreachable_cost or self.problem.menu(worlds) != 0) continue;
                var remaining = selected;
                while (remaining != 0) : (remaining &= remaining - 1) {
                    const i = @ctz(remaining);
                    const probe = self.probes[i];
                    const price = probeCost(probe, worlds, self) orelse continue;
                    if (price > self.ceiling - spent) continue;
                    state.choices |= bit(i);
                    const next = spent + probe.price;
                    for (probe.outcomes) |answer| {
                        const child = worlds & answer;
                        if (child == 0) continue;
                        const previous = &self.entry(child).price.phase.spent;
                        previous.* = @min(previous.*, next);
                    }
                }
                live |= state.choices;
            }
            if (required & ~live != 0) return null;
            while (worlds != self.active) {
                worlds = (worlds -% self.active) & self.active;
                const state = self.entry(worlds);
                const bounds = self.obligations(worlds, state.choices, required, live);
                state.* = .{ .bounds = bounds };
            }
            if (root.bounds.forbidden == impossible) return null;
            const remaining = live & ~root.bounds.forbidden;
            if (remaining != live) return self.affordable(required | root.bounds.required, remaining);
            return .{ .probes = live, .mandatory = root.bounds.required, .cost = cost };
        }

        fn emit(self: *Planner, probes: u64, cost: u64) void {
            if (self.count == self.output.len) {
                self.cutoff = probes;
                return;
            }
            self.output[self.count] = .{ .probes = probes, .cost = cost };
            self.count += 1;
        }

        fn substitute(self: *Planner, start: usize, target: u64, lower: u64) bool {
            const options = self.substitutes[@ctz(target)] & lower;
            if (options == 0) return false;
            const source = options & -%options;
            for (self.output[start..self.count]) |prior| {
                if (prior.probes & source == 0) continue;
                const probes = prior.probes ^ source ^ target;
                if (probes >= self.cutoff) break;
                self.emit(probes, prior.cost);
            }
            return true;
        }

        fn block(self: *Planner, fixed: u64, optional: u64, known: ?Candidate) void {
            var required = fixed;
            if (required >= self.cutoff) return;
            const excluded = self.forbidden(required, required | optional);
            if (excluded == impossible) return;
            const upper = required | (optional & ~excluded);
            const live = if (known != null and known.?.probes == upper)
                known.?
            else
                self.affordable(required, upper) orelse return;
            required |= live.mandatory;
            if (self.forbidden(required, live.probes) == impossible) return;
            const extra = live.probes & ~required;
            if (extra == 0) return self.emit(required, live.cost);
            const split = std.math.floorPowerOfTwo(u64, extra);
            const rest = extra ^ split;
            const start = self.count;
            self.block(required, rest, null);
            if (!self.substitute(start, split, rest)) self.block(required | split, rest, live);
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
        if (limit == 0) return .{ .alternatives = output[0..0], .checked = 0, .total = total };
        const bytes = std.mem.sliceAsBytes(table.steps);
        comptime std.debug.assert(@sizeOf(Planner.Cell) <= @sizeOf(Step));
        const cells = std.mem.bytesAsSlice(Planner.Cell, bytes[0 .. table.steps.len * @sizeOf(Planner.Cell)]);
        defer @memset(table.steps, .impossible);
        var planner = Planner{
            .problem = self,
            .probes = probes,
            .active = worlds,
            .cells = cells,
            .ceiling = ceiling,
            .output = output,
            .cutoff = limit,
        };
        planner.indexRefinements();
        planner.block(0, 0, null);
        var selected: u64 = 1;
        while (selected < planner.cutoff) {
            if (std.math.isPowerOfTwo(selected) and planner.substitute(0, selected, selected - 1)) {
                selected *= 2;
                continue;
            }
            const aligned = selected & -%selected;
            const width = @min(aligned, std.math.floorPowerOfTwo(u64, limit - selected));
            planner.block(selected, width - 1, null);
            selected += width;
        }
        const choices = output[0..planner.count];
        std.mem.sort(Alternative, choices, {}, Alternative.before);
        return .{ .alternatives = choices, .checked = planner.cutoff, .total = total, .visited = planner.visited };
    }
};
