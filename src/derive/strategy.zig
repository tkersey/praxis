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

    fn view(move: Move) u64 {
        return @as(u64, @backingInt(move.actor)) << 32 | @backingInt(move.history);
    }

    fn compare(key: u64, other: u64) std.math.Order {
        return std.math.order(key, other);
    }

    fn distinct(moves: []const Move, keys: []u64) Error!void {
        var remaining = moves;
        while (remaining.len != 0) {
            const batch = keys[0..@min(keys.len, remaining.len)];
            for (batch, remaining[0..batch.len]) |*key, move| key.* = view(move);
            std.mem.sortUnstable(u64, batch, {}, std.sort.asc(u64));
            for (batch[1..], batch[0 .. batch.len - 1]) |key, prev| {
                if (key == prev) return error.DuplicateView;
            }
            remaining = remaining[batch.len..];
            for (remaining) |move| {
                const key = view(move);
                if (key < batch[0] or key > batch[batch.len - 1]) continue;
                if (std.sort.binarySearch(u64, batch, key, compare) != null) {
                    return error.DuplicateView;
                }
            }
        }
    }

    fn validateViews(moves: []const Move, scratch: []Binding) Error!void {
        if (moves.len < 2) return;
        for (moves[1..], moves[0 .. moves.len - 1]) |move, prev| {
            if (view(move) <= view(prev)) break;
        } else return;
        var local: [256]u64 = undefined;
        if (moves.len <= local.len or scratch.len < moves.len) return distinct(moves, &local);
        const bindings = scratch[0..moves.len];
        const raw = std.mem.sliceAsBytes(bindings);
        const offset = std.mem.alignPointerOffset(raw.ptr, @alignOf(u64)).?;
        const bytes: []align(@alignOf(u64)) u8 = @alignCast(raw[offset..]);
        defer @memset(bindings, .{ .action = 0 });
        return distinct(moves, std.mem.bytesAsSlice(u64, bytes[0 .. bytes.len / 8 * 8]));
    }

    fn programs(self: Game, through: *usize) Error!u64 {
        var count: u64 = 1;
        for (self.moves, 0..) |move, i| {
            if (move.actions == 0) return error.InvalidMove;
            through.* = i + 1;
            if (move.committed) |action| {
                if (action >= move.actions) return error.InvalidMove;
            } else {
                count = std.math.mul(u64, count, move.actions) catch return error.DomainOverflow;
            }
        }
        return count;
    }

    pub fn domain(self: Game) Error!u64 {
        return self.prepare(null);
    }

    fn prepare(self: Game, work: ?Workspace) Error!u64 {
        if (self.nodes.len == 0) return error.EmptyDomain;
        if (work) |w| {
            if (w.bindings.len < self.moves.len or w.nodes.len < self.nodes.len) {
                return error.InsufficientSpace;
            }
        }
        var through: usize = 0;
        const total = self.programs(&through);
        try validateViews(self.moves[0..through], if (work) |w| w.bindings else &.{});
        const count = try total;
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

    pub fn project(
        self: Game,
        index: u64,
        actor: Actor,
        work: Workspace,
        out: []Local,
    ) Error![]const Local {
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

    fn bestStep(
        self: Observation,
        worlds: u64,
        probes: []const Probe,
        selected: u64,
        table: anytype,
    ) Step {
        const actions = self.menu(worlds);
        if (actions != 0) return .{ .menu = actions };
        var result: Step = .impossible;
        var remaining = selected;
        while (remaining != 0) : (remaining &= remaining - 1) {
            const index = @ctz(remaining);
            const price = probeCost(probes[index], worlds, table) orelse continue;
            if (result.cost()) |best| if (best <= price) continue;
            result = .{ .probe = .{ .index = @intCast(index), .cost = price } };
        }
        return result;
    }

    fn solve(self: Observation, probes: []const Probe, selected: u64, table: Table) Step {
        @memset(table.steps, .impossible);
        var worlds: u64 = 0;
        while (worlds != table.active) {
            worlds = (worlds -% table.active) & table.active;
            table.entry(worlds).* = self.bestStep(worlds, probes, selected, table);
        }
        return table.steps[table.steps.len - 1];
    }

    pub fn derive(
        self: Observation,
        worlds: u64,
        probes: []const Probe,
        selected: u64,
        steps: []Step,
    ) Error!Step {
        const table = try self.prepare(worlds, probes, steps, .by_mask);
        if (selected >= bit(probes.len)) return error.InvalidProbe;
        return self.solve(probes, selected, table);
    }

    pub fn policy(
        self: Observation,
        worlds: u64,
        probes: []const Probe,
        selected: u64,
        scratch: []Step,
    ) Error!Policy {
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

        const visited_child = bit(63);
        const may_follow = bit(63);
        const maximal_child = bit(62);
        const tested = bit(61);
        const all_immediate = bit(60);
        const retained = bit(59);
        const discarded = bit(58);
        const unreachable_cost = discarded - 1;
        const Bounds = extern struct {
            required: u64,
            forbidden: u64,
        };
        const Cell = extern union {
            first_word: u64,
            fork: extern struct { choices: u64, flags: u64 },
            price: extern struct { best: u64, spent: u64 },
            uses: extern struct { choices: u64 = 0, covering: u64 = 0 },
            bounds: Bounds,

            fn cost(self: Cell) ?u64 {
                const best = self.price.best & unreachable_cost;
                return if (best == unreachable_cost) null else best;
            }
        };

        fn constrainStep(
            self: *Planner,
            probe: Probe,
            peers: *[64]u64,
            required: u64,
            excluded: u64,
        ) u64 {
            var largest: u64 = 0;
            var seen: u64 = 0;
            for (probe.outcomes) |answer| {
                const child = answer & self.active;
                if (child & (required | excluded) != required) continue;
                var rest = child;
                while (rest != 0) : (rest &= rest - 1) {
                    if (peers[@ctz(rest)] & ~child != 0) break;
                } else continue;
                if (self.problem.menu(child) != 0) continue;
                largest = @max(largest, child);
                seen |= child;
            }
            if (largest == 0) return 0;
            var cover = largest;
            for (probe.outcomes) |answer| {
                if (answer & largest == largest) cover = @max(cover, answer & self.active);
            }
            var rest = cover;
            while (rest != 0) : (rest &= rest - 1) peers[@ctz(rest)] &= cover;
            return seen & ~cover;
        }

        fn constrainPeers(
            self: *Planner,
            probe: Probe,
            peers: *[64]u64,
            initial_required: u64,
            initial_excluded: u64,
        ) void {
            const Frame = struct { required: u64, skip: u64, outside: u64 };
            const first = self.constrainStep(probe, peers, initial_required, initial_excluded);
            if (first == 0) return;
            var stack: [65]Frame = undefined;
            stack[0] = .{
                .required = initial_required,
                .skip = initial_excluded,
                .outside = first,
            };
            var depth: usize = 1;
            while (depth > 0) {
                const frame = &stack[depth - 1];
                if (frame.outside == 0) {
                    depth -= 1;
                    continue;
                }
                const next = frame.outside & -%frame.outside;
                frame.outside &= frame.outside - 1;
                const child_required = frame.required | next;
                const child_excluded = frame.skip;
                frame.skip |= next;
                const child = self.constrainStep(probe, peers, child_required, child_excluded);
                if (child != 0) {
                    std.debug.assert(depth < stack.len);
                    stack[depth] = .{
                        .required = child_required,
                        .skip = child_excluded,
                        .outside = child,
                    };
                    depth += 1;
                }
            }
        }

        fn reduceWorlds(self: *Planner, selected: u64) void {
            var peers: [64]u64 = @splat(0);
            var remaining = self.active;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const i = @ctz(remaining);
                var others = remaining & (remaining - 1);
                while (others != 0) : (others &= others - 1) {
                    const j = @ctz(others);
                    if (self.problem.allowed[i] != self.problem.allowed[j]) continue;
                    peers[i] |= bit(j);
                    peers[j] |= bit(i);
                }
            }
            if (std.mem.allEqual(u64, &peers, 0)) return;
            var probes = selected;
            while (probes != 0) : (probes &= probes - 1) {
                self.constrainPeers(self.probes[@ctz(probes)], &peers, 0, 0);
            }
            remaining = self.active;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const i = @ctz(remaining);
                if (peers[i] & self.active != 0) self.active &= ~bit(i);
            }
            std.debug.assert(self.active != 0);
            const active_count = @popCount(self.active);
            std.debug.assert(active_count < @bitSizeOf(usize));
            self.cells.len = @as(usize, 1) << @intCast(active_count);
        }

        fn entry(self: *Planner, worlds: u64) *Cell {
            return &self.cells[Policy.index(self.active, worlds)];
        }

        const Arrival = struct {
            cost: u64,
            pending: *usize,

            fn reach(self: Arrival, state: *Cell) void {
                if (state.price.spent == unreachable_cost) self.pending.* += 1;
                state.price.spent = @min(state.price.spent, self.cost);
            }
        };

        const Branch = struct {
            live: u64,
            budget: u64,
            next: union(enum) { join: Join, forward: Arrival },
        };

        const Join = struct {
            possible: u64,
            companions: *[63]u64,

            fn combine(self: *Join, other: u64) void {
                var left = self.possible;
                while (left != 0) : (left &= left - 1) self.companions[@ctz(left)] |= other;
                var right = other;
                while (right != 0) : (right &= right - 1) {
                    self.companions[@ctz(right)] |= self.possible;
                }
                self.possible |= other;
            }
        };

        fn hasLargerAnswer(probe: Probe, worlds: u64, child: u64) bool {
            for (probe.outcomes) |answer| {
                const other = worlds & answer;
                if (child != other and child & other == child) return true;
            }
            return false;
        }

        fn immediate(self: *Planner, child: u64, choices: u64) u64 {
            var direct: u64 = 0;
            var remaining = choices;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const i = @ctz(remaining);
                for (self.probes[i].outcomes) |answer| {
                    const next = child & answer;
                    if (next != 0 and self.problem.menu(next) == 0) break;
                } else direct |= bit(i);
            }
            return direct;
        }

        const Choices = struct { first: u64 = 0, later: bool = false };

        fn choicesAt(self: *Planner, child: u64, branch: *const Branch, wanted: u64) Choices {
            var choices: Choices = .{};
            var remaining = wanted;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const i = @ctz(remaining);
                const probe = self.probes[i];
                if (probe.price > branch.budget) continue;
                const price = probeCost(probe, child, self) orelse continue;
                if (price <= branch.budget) choices.first |= bit(i) else choices.later = true;
            }
            return choices;
        }

        fn covered(self: *Planner, worlds: u64, probe: Probe, child: u64) bool {
            const choices = self.entry(child).fork.choices;
            const direct = if (self.entry(child).fork.flags & all_immediate != 0)
                choices
            else
                self.immediate(child, choices);
            if (direct == 0) return false;
            var scanned: usize = 0;
            defer {
                for (probe.outcomes[0..scanned]) |answer| {
                    const other = worlds & answer;
                    if (other != 0) self.entry(other).fork.flags &= ~tested;
                }
            }
            for (probe.outcomes, 1..) |answer, end| {
                const other = worlds & answer;
                if (other == 0 or other == child) continue;
                const sibling = &self.entry(other).fork;
                if (sibling.flags & (maximal_child | tested) != maximal_child) continue;
                const covers = other < child or
                    sibling.choices != choices or
                    sibling.flags & all_immediate == 0;
                if (sibling.choices & ~direct == 0 and covers) return true;
                sibling.flags |= tested;
                scanned = end;
            }
            return false;
        }

        fn propagateBranchChildren(
            self: *Planner,
            worlds: u64,
            probe: Probe,
            branch: *Branch,
            count: usize,
        ) void {
            if (count > 1) {
                for (probe.outcomes) |answer| {
                    const child = answer & worlds;
                    if (child == 0) continue;
                    const state = self.entry(child);
                    const child_mask = maximal_child | retained | discarded;
                    if (state.fork.flags & child_mask != maximal_child) continue;
                    state.fork.flags |= if (self.covered(worlds, probe, child))
                        discarded
                    else
                        retained;
                }
            }
            for (probe.outcomes) |answer| {
                const child = answer & worlds;
                if (child == 0) continue;
                const state = self.entry(child);
                const flags = state.fork.flags;
                if (flags & maximal_child == 0) continue;
                var choices = Choices{
                    .first = state.fork.choices,
                    .later = flags & may_follow != 0,
                };
                if (count > 1) {
                    const cheapest = self.problem.bestStep(child, self.probes, choices.first, self);
                    state.price.best = cheapest.cost().?;
                }
                state.price.spent = flags & unreachable_cost;
                if (flags & discarded != 0) continue;
                switch (branch.next) {
                    .forward => |arrival| arrival.reach(state),
                    .join => |*join| {
                        if (count == 1) {
                            const paired = join.possible | join.companions[@ctz(join.possible)];
                            choices = self.choicesAt(child, branch, branch.live & ~paired);
                        }
                        const more = if (choices.later)
                            self.arrivals(child, branch.live, branch.budget, .collect)
                        else
                            choices.first;
                        join.combine(more);
                    },
                }
            }
        }

        fn propagate(self: *Planner, worlds: u64, probe: Probe, action: union(enum) {
            branch: *Branch,
            arrival: Arrival,
            requirements: *Bounds,
        }) void {
            var count: usize = 0;
            for (probe.outcomes) |answer| {
                const child = answer & worlds;
                if (child == 0 or self.problem.menu(child) != 0) continue;
                const state = self.entry(child);
                if (state.first_word & visited_child != 0) continue;
                defer state.first_word |= visited_child;
                if (hasLargerAnswer(probe, worlds, child)) continue;
                switch (action) {
                    .branch => {
                        state.fork.flags |= maximal_child;
                        count += 1;
                    },
                    .arrival => |arrival| arrival.reach(state),
                    .requirements => |bounds| {
                        bounds.required |= state.bounds.required;
                        bounds.forbidden |= state.bounds.forbidden;
                    },
                }
            }
            for (probe.outcomes) |answer| {
                const child = answer & worlds;
                if (child == 0) continue;
                const state = self.entry(child);
                if (state.first_word & visited_child == 0) continue;
                state.first_word &= ~visited_child;
                if (count <= 1 or state.fork.flags & maximal_child == 0) continue;
                const choices = self.choicesAt(child, action.branch, action.branch.live);
                state.fork.choices = choices.first;
                if (choices.later) state.fork.flags |= may_follow;
                if (self.immediate(child, choices.first) == choices.first) {
                    state.fork.flags |= all_immediate;
                }
            }
            if (count == 0) return;
            self.propagateBranchChildren(worlds, probe, action.branch, count);
        }

        const Candidate = struct {
            probes: u64,
            mandatory: u64,
            cost: u64,
        };

        const impossible = std.math.maxInt(u64);
        const terminal = Bounds{ .required = 0, .forbidden = 0 };

        fn indexRefinements(self: *Planner, live: u64, companions: *const [63]u64) u64 {
            self.cells[0].uses = .{};
            for (self.probes, 0..) |probe, i| {
                if (live & bit(i) == 0) continue;
                for (probe.outcomes) |answer| {
                    self.entry(answer & self.active).uses.covering |= bit(i);
                }
                for (self.probes, 0..) |other, j| {
                    if (i != j and live & bit(j) != 0 and probe.price <= other.price) {
                        self.incompatible[i] |= bit(j);
                    }
                }
            }
            var slot = self.cells.len - 1;
            while (slot != 0) : (slot -= 1) {
                const contained = self.cells[slot].uses.covering;
                if (contained == 0) continue;
                var subset = slot;
                while (subset != 0) : (subset &= subset - 1) {
                    self.cells[slot ^ (subset & -%subset)].uses.covering |= contained;
                }
            }
            var worlds = self.active;
            while (worlds != 0) : (worlds = (worlds - 1) & self.active) {
                const choices = self.entry(worlds).uses.choices;
                if (choices == 0) continue;
                var remaining = live;
                while (remaining != 0) : (remaining &= remaining - 1) {
                    const i = @ctz(remaining);
                    var replaces = self.incompatible[i] & choices;
                    if (replaces == 0) continue;
                    if (choices & bit(i) == 0) {
                        self.incompatible[i] &= ~choices;
                        continue;
                    }
                    for (self.probes[i].outcomes) |answer| {
                        const child = worlds & answer;
                        if (child == 0 or self.problem.menu(child) != 0) continue;
                        replaces &= self.entry(child).uses.covering;
                        if (replaces == 0) break;
                    }
                    self.incompatible[i] &= ~choices | replaces;
                }
            }
            var representatives = live;
            for (0..self.probes.len) |i| {
                var earlier = self.incompatible[i] & (bit(i) - 1);
                while (earlier != 0) : (earlier &= earlier - 1) {
                    if (self.incompatible[@ctz(earlier)] & bit(i) == 0) continue;
                    self.substitutes[i] = earlier & -%earlier;
                    representatives &= ~bit(i);
                    break;
                }
            }
            for (0..self.probes.len) |i| {
                var rest = self.incompatible[i];
                while (rest != 0) : (rest &= rest - 1) self.incompatible[@ctz(rest)] |= bit(i);
            }
            for (0..self.probes.len) |i| {
                if (representatives & bit(i) == 0) continue;
                self.incompatible[i] |= representatives & ~(companions[i] | bit(i));
            }
            return representatives;
        }

        fn indexCompanions(self: *Planner, live: u64, companions: *[63]u64) void {
            var worlds: u64 = 0;
            while (worlds != self.active) {
                worlds = (worlds -% self.active) & self.active;
                const state = self.entry(worlds);
                const spent = state.price.spent;
                state.price.spent = unreachable_cost;
                if (spent == unreachable_cost) continue;
                var remaining = live;
                while (remaining != 0) : (remaining &= remaining - 1) {
                    const i = @ctz(remaining);
                    const probe = self.probes[i];
                    const price = probeCost(probe, worlds, self) orelse continue;
                    if (price > self.ceiling - spent) continue;
                    var branch = Branch{
                        .next = .{ .join = .{ .possible = bit(i), .companions = companions } },
                        .budget = self.ceiling - spent - probe.price,
                        .live = live,
                    };
                    self.propagate(worlds, probe, .{ .branch = &branch });
                }
            }
        }

        fn priorExclusions(
            initial_priors: []const Alternative,
            required: u64,
            available: u64,
            initial_blocked: u64,
            found: ?*u64,
        ) u64 {
            if (initial_priors.len == 0) return initial_blocked;
            var stack: [65][]const Alternative = undefined;
            stack[0] = initial_priors;
            var depth: usize = 1;
            var blocked = initial_blocked;
            while (depth > 0) {
                depth -= 1;
                const priors = stack[depth];
                if (priors.len == 0) continue;
                const first = priors[0].probes;
                const change = first ^ priors[priors.len - 1].probes;
                const prefix = if (change == 0)
                    first
                else
                    first & ~((std.math.floorPowerOfTwo(u64, change) << 1) - 1);
                if (prefix & (~available | blocked) != 0) continue;
                const missing = prefix & ~required;
                if (@popCount(missing) > 1) continue;
                if (change == 0) {
                    if (missing != 0) {
                        blocked |= missing;
                        continue;
                    }
                    if (found) |out| out.* = first;
                    return impossible;
                }
                const mid = priors.len / 2;
                std.debug.assert(depth + 2 <= stack.len);
                stack[depth] = priors[mid..];
                stack[depth + 1] = priors[0..mid];
                depth += 2;
            }
            return blocked;
        }

        fn forbidden(self: *Planner, required: u64, available: u64) u64 {
            var result: u64 = 0;
            var rest = required;
            while (rest != 0) : (rest &= rest - 1) result |= self.incompatible[@ctz(rest)];
            if (result & required != 0) return impossible;
            return priorExclusions(self.output[0..self.count], required, available, result, null);
        }

        fn obligations(
            self: *Planner,
            worlds: u64,
            choices: u64,
            required: u64,
            available: u64,
        ) Bounds {
            if (choices == 0) return terminal;
            var common = Bounds{ .required = bit(self.probes.len) - 1, .forbidden = impossible };
            var remaining = choices;
            while (remaining != 0) : (remaining &= remaining - 1) {
                const i = @ctz(remaining);
                var branch = Bounds{ .required = required | bit(i), .forbidden = 0 };
                self.propagate(worlds, self.probes[i], .{ .requirements = &branch });
                branch.forbidden |= self.forbidden(branch.required, available);
                if (branch.required & branch.forbidden != 0) continue;
                common.required &= branch.required;
                common.forbidden &= branch.forbidden;
                if (common.required == required and common.forbidden == 0) break;
            }
            return common;
        }

        fn arrivals(
            self: *Planner,
            start: u64,
            selected: u64,
            budget: u64,
            comptime mode: enum { price, collect, record },
        ) u64 {
            self.entry(start).price.spent = 0;
            var pending: usize = 1;
            var live: u64 = 0;
            var worlds = start;
            while (worlds != 0) : (worlds = (worlds - 1) & start) {
                if (mode == .collect and pending == 0) break;
                const state = self.entry(worlds);
                const spent = state.price.spent;
                if (mode == .record) state.* = .{ .uses = .{} };
                if (spent == unreachable_cost) continue;
                pending -= 1;
                if (mode == .collect) state.price.spent = unreachable_cost;
                if (self.problem.menu(worlds) != 0) continue;
                var remaining = selected;
                while (remaining != 0) : (remaining &= remaining - 1) {
                    const i = @ctz(remaining);
                    const probe = self.probes[i];
                    if (probe.price > budget - spent) continue;
                    const price = probeCost(probe, worlds, self) orelse continue;
                    if (price > budget - spent) continue;
                    if (mode == .record) state.uses.choices |= bit(i);
                    live |= bit(i);
                    const arrival = Arrival{ .cost = spent + probe.price, .pending = &pending };
                    if (mode == .collect) {
                        var branch = Branch{
                            .next = .{ .forward = arrival },
                            .budget = budget - arrival.cost,
                            .live = selected,
                        };
                        self.propagate(worlds, probe, .{ .branch = &branch });
                    } else self.propagate(worlds, probe, .{ .arrival = arrival });
                }
            }
            return live;
        }

        fn affordable(
            self: *Planner,
            initial_required: u64,
            initial_selected: u64,
            initial_pass: bool,
        ) ?Candidate {
            var required = initial_required;
            var selected = initial_selected;
            var initial = initial_pass;
            for (0..65) |_| {
                if (@popCount(selected) < 2) return null;
                self.visited += 1;
                var worlds: u64 = 0;
                while (worlds != self.active) {
                    worlds = (worlds -% self.active) & self.active;
                    const step = self.problem.bestStep(worlds, self.probes, selected, self);
                    self.entry(worlds).* = .{ .price = .{
                        .best = step.cost() orelse unreachable_cost,
                        .spent = unreachable_cost,
                    } };
                }
                const root = self.entry(self.active);
                const cost = root.cost() orelse return null;
                if (cost > self.ceiling) return null;
                var live = selected;
                if (initial) {
                    var companions: [63]u64 = @splat(0);
                    live = self.arrivals(self.active, selected, self.ceiling, .price);
                    self.indexCompanions(live, &companions);
                    const rec = self.arrivals(self.active, live, self.ceiling, .record);
                    live = self.indexRefinements(rec, &companions);
                } else live = self.arrivals(self.active, selected, self.ceiling, .record);
                if (required & ~live != 0) return null;
                worlds = 0;
                while (worlds != self.active) {
                    worlds = (worlds -% self.active) & self.active;
                    const state = self.entry(worlds);
                    const choices = state.uses.choices & live;
                    state.* = .{ .bounds = self.obligations(worlds, choices, required, live) };
                }
                if (root.bounds.forbidden == impossible) return null;
                const remaining = live & ~root.bounds.forbidden;
                if (remaining == live) {
                    return .{ .probes = live, .mandatory = root.bounds.required, .cost = cost };
                }
                required |= root.bounds.required;
                selected = remaining;
                initial = false;
            }
            return null;
        }

        fn emit(self: *Planner, probes: u64, cost: u64) void {
            if (probes >= self.cutoff) return;
            if (self.count == self.output.len) {
                if (self.count == 0 or self.output[self.count - 1].probes < probes) {
                    self.cutoff = probes;
                    return;
                }
                self.count -= 1;
                self.cutoff = self.output[self.count].probes;
            }
            var slot = self.count;
            while (slot != 0 and self.output[slot - 1].probes > probes) : (slot -= 1) {
                self.output[slot] = self.output[slot - 1];
            }
            self.output[slot] = .{ .probes = probes, .cost = cost };
            self.count += 1;
        }

        fn retain(self: *Planner, index: usize, value: Alternative) void {
            if (index < self.output.len) {
                self.output[index] = value;
            } else self.cutoff = value.probes;
        }

        fn expand(self: *Planner, source: u64, target: u64) void {
            if (target >= self.cutoff) return;
            const delta = target - source;
            const limit = self.cutoff - delta;
            var left = self.count;
            var end = left;
            for (self.output[0..left]) |prior| {
                if (prior.probes >= limit) break;
                if (prior.probes & source != 0) end += 1;
            }
            self.count = @min(end, self.output.len);
            var i = left;
            while (end > left) {
                i -= 1;
                const prior = self.output[i];
                if (prior.probes >= limit or prior.probes & source == 0) continue;
                const expanded = prior.probes + delta;
                while (self.output[left - 1].probes > expanded) {
                    left -= 1;
                    end -= 1;
                    self.retain(end, self.output[left]);
                }
                end -= 1;
                self.retain(end, .{ .probes = expanded, .cost = prior.cost });
            }
        }

        fn choose(self: *Planner, live: u64, extra: u64) u64 {
            if (live >= self.cutoff) return std.math.floorPowerOfTwo(u64, extra);
            var prior = live;
            _ = priorExclusions(self.output[0..self.count], live, live, 0, &prior);
            var choices = prior & extra;
            var best: u64 = 0;
            var most: u7 = 0;
            while (choices != 0) : (choices &= choices - 1) {
                const i = @ctz(choices);
                const conflicts = @popCount(self.incompatible[i] & extra);
                if (conflicts >= most) {
                    most = conflicts;
                    best = bit(i);
                }
            }
            return best;
        }

        fn block(
            self: *Planner,
            initial_fixed: u64,
            initial_optional: u64,
            initial_known: ?Candidate,
        ) void {
            const Frame = struct { fixed: u64, optional: u64, known: ?Candidate };
            var stack: [65]Frame = undefined;
            stack[0] = .{
                .fixed = initial_fixed,
                .optional = initial_optional,
                .known = initial_known,
            };
            var depth: usize = 1;
            while (depth > 0) {
                depth -= 1;
                const frame = stack[depth];
                var required = frame.fixed;
                if (required >= self.cutoff) continue;
                const excluded = self.forbidden(required, required | frame.optional);
                if (excluded == impossible) continue;
                var upper = required | (frame.optional & ~excluded);
                while (upper >= self.cutoff) {
                    const highest = std.math.floorPowerOfTwo(u64, upper & ~required);
                    if (required | highest < self.cutoff) break;
                    upper ^= highest;
                }
                const live = if (frame.known != null and frame.known.?.probes == upper)
                    frame.known.?
                else
                    self.affordable(required, upper, false) orelse continue;
                required |= live.mandatory;
                if (required >= self.cutoff) continue;
                if (self.forbidden(required, live.probes) == impossible) continue;
                const extra = live.probes & ~required;
                if (extra == 0) {
                    self.emit(required, live.cost);
                    continue;
                }
                const split = self.choose(live.probes, extra);
                const rest = extra ^ split;
                std.debug.assert(depth + 2 <= stack.len);
                stack[depth] = .{ .fixed = required | split, .optional = rest, .known = live };
                stack[depth + 1] = .{ .fixed = required, .optional = rest, .known = null };
                depth += 2;
            }
        }

        fn scanProbes(
            self: *Planner,
            worlds: u64,
            limit: u64,
        ) struct { singles: u64, available: u64 } {
            var singles: u64 = 0;
            var unresolved: u64 = 0;
            var available: u64 = 0;
            scan: for (self.probes, 0..) |probe, i| {
                if (bit(i) >= limit) break;
                if (probe.price > self.ceiling) continue;
                var resolves = true;
                for (probe.outcomes) |answer| {
                    const child = answer & worlds;
                    if (child == worlds) continue :scan;
                    if (child != 0 and self.problem.menu(child) == 0) resolves = false;
                }
                if (resolves) {
                    self.visited += 1;
                    if (@popCount(singles) == self.output.len) {
                        self.cutoff = bit(i);
                        break;
                    }
                    singles |= bit(i);
                } else {
                    var earlier = unresolved;
                    while (earlier != 0) : (earlier &= earlier - 1) {
                        const j = @ctz(earlier);
                        const pair = bit(i) | bit(j);
                        if (pair >= limit) break;
                        if (self.probes[j].price <= self.ceiling - probe.price) available |= pair;
                    }
                    unresolved |= bit(i);
                }
            }
            return .{ .singles = singles, .available = available };
        }

        fn run(self: *Planner, worlds: u64, limit: u64, steps: []Step) void {
            const scanned = self.scanProbes(worlds, limit);
            if (scanned.available != 0) {
                self.reduceWorlds(scanned.available);
                const used = @divCeil(std.mem.sliceAsBytes(self.cells).len, @sizeOf(Step));
                defer @memset(steps[0..used], .impossible);
                if (self.affordable(0, scanned.available, true)) |live| {
                    self.block(0, live.probes, live);
                    for (self.substitutes, 0..) |source, i| {
                        if (source != 0) self.expand(source, bit(i));
                    }
                }
            }
            var singles = scanned.singles;
            while (singles != 0) : (singles &= singles - 1) {
                const i = @ctz(singles);
                self.emit(bit(i), self.probes[i].price);
            }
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
        const empty = self.menu(worlds) != 0;
        if (empty or limit == 1) {
            const emit = empty and output.len != 0;
            if (emit) output[0] = .{ .probes = 0, .cost = 0 };
            return .{
                .alternatives = output[0..@intFromBool(emit)],
                .checked = if (empty and !emit) 0 else limit,
                .total = total,
                .visited = 1,
            };
        }
        var active = worlds;
        while (active != 0) : (active &= active - 1) {
            if (self.allowed[@ctz(active)] == 0) {
                return .{
                    .alternatives = output[0..0],
                    .checked = limit,
                    .total = total,
                    .visited = 1,
                };
            }
        }
        const bytes = std.mem.sliceAsBytes(table.steps);
        comptime std.debug.assert(@sizeOf(Planner.Cell) <= @sizeOf(Step));
        const cell_bytes = table.steps.len * @sizeOf(Planner.Cell);
        const cells = std.mem.bytesAsSlice(Planner.Cell, bytes[0..cell_bytes]);
        var planner = Planner{
            .problem = self,
            .probes = probes,
            .active = worlds,
            .cells = cells,
            .ceiling = ceiling,
            .output = output,
            .cutoff = limit,
            .visited = 1,
        };
        planner.run(worlds, limit, table.steps);
        const choices = output[0..planner.count];
        std.mem.sort(Alternative, choices, {}, Alternative.before);
        return .{
            .alternatives = choices,
            .checked = planner.cutoff,
            .total = total,
            .visited = planner.visited,
        };
    }
};
