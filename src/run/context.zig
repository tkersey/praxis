const std = @import("std");
const run = @import("root.zig");
const check = @import("check");

const d = @import("praxis_data");
const Allocator = std.mem.Allocator;
const Limits = d.DerivationLimits;

pub const Natural = @import("natural.zig");
pub const Cursor = @import("cursor.zig").Cursor;

const Index = struct {
    alloc: Allocator,
    storage: []u8,
    id: check.Identity,
    parent: []align(1) u32,
    label: []u8,
    longest: usize = 0,
    total: u64 = 0,

    const header = @sizeOf(Index) + @alignOf(Index) - 1;
    const row_bytes = @sizeOf(u32) + 1;
    const scratch_bytes = 3 * @sizeOf(u32);
    const pushes_per_row = 6;

    fn capacity(budget: *const Limits) usize {
        return @min(
            budget.max_states,
            budget.max_edges / 2,
            budget.max_frontier_bytes / scratch_bytes,
            (budget.max_proof_bytes -| header) / row_bytes,
        );
    }

    fn push(m: d.Machine, state: u32, letter: usize) u32 {
        return m.edges[@as(usize, state) * m.action_count + letter].target;
    }

    fn prove(self: *Index, m: d.Machine, budget: *Limits) !void {
        const n = self.parent.len;
        const temp = try self.alloc.alloc(u8, n * scratch_bytes);
        defer self.alloc.free(temp);
        const words = std.mem.bytesAsSlice(u32, temp);
        const queue = words[0..n];
        const prepend = std.mem.bytesAsSlice([2]u32, temp[n * @sizeOf(u32) ..]);
        try budget.charge(0);
        const unseen = std.math.maxInt(u32);
        @memset(self.parent, unseen);
        self.parent[0] = 0;
        queue[0] = 0;
        prepend[0] = .{ push(m, 0, 0), push(m, 0, 1) };
        var cursor: usize = 0;
        var count: usize = 1;
        var depth: usize = 0;
        while (cursor < count) : (depth += 1) {
            const end = count;
            while (cursor < end) : (cursor += 1) {
                try budget.charge(pushes_per_row);
                const s = queue[cursor];
                for (0..2) |y| {
                    const t = push(m, s, y);
                    const pair = [2]u32{ push(m, prepend[s][0], y), push(m, prepend[s][1], y) };
                    if (self.parent[t] == unseen) {
                        self.parent[t] = s;
                        self.label[t] = @intCast(y);
                        prepend[t] = pair;
                        queue[count] = t;
                        count += 1;
                        self.longest = depth + 1;
                        self.total += depth + 1;
                    } else if (!std.meta.eql(pair, prepend[t])) return error.JoinUnsupported;
                }
            }
        }
        if (count != n) return error.JoinUnsupported;
    }
};

pub const JoinIndex = opaque {
    fn index(self: *const JoinIndex) *const Index {
        return @ptrCast(@alignCast(self));
    }

    pub fn deinit(self: *const JoinIndex) void {
        const owner = self.index();
        owner.alloc.free(owner.storage);
    }

    pub fn maxLength(self: *const JoinIndex) usize {
        return self.index().longest;
    }

    pub fn totalLength(self: *const JoinIndex) u64 {
        return self.index().total;
    }
};
pub const LatePlan = opaque {
    fn checked(self: *const LatePlan) *const check.CheckedPlan {
        return @ptrCast(self);
    }

    pub fn prepareJoin(self: *const LatePlan, alloc: Allocator, budget: *Limits) !*const JoinIndex {
        const m = self.checked().machine();
        const n = m.states.len - 1;
        if (n > Index.capacity(budget)) return error.Exhausted;
        const bytes = Index.header + n * Index.row_bytes;
        // Reserve the parent initialization and both root pushes before either allocation.
        try budget.charge(n + 2);
        const storage = try alloc.alloc(u8, bytes);
        errdefer alloc.free(storage);
        const offset = std.mem.alignPointerOffset(storage.ptr, @alignOf(Index)).?;
        const owner: *Index = @ptrCast(@alignCast(storage[offset..].ptr));
        owner.* = .{
            .alloc = alloc,
            .storage = storage,
            .id = self.checked().identity(),
            .parent = std.mem.bytesAsSlice(u32, storage[Index.header..][0 .. n * @sizeOf(u32)]),
            .label = storage[storage.len - n ..],
        };
        try owner.prove(m, budget);
        try budget.charge(0);
        return @ptrCast(owner);
    }

    pub fn deinit(self: *const LatePlan) void {
        self.checked().deinit();
    }
};

pub fn admitLate(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    expected: check.Identity,
    limits: check.Limits,
) !*const LatePlan {
    return asLate(try check.admit(alloc, bytes, expected, limits));
}

fn asLate(plan: *const check.CheckedPlan) !*const LatePlan {
    errdefer plan.deinit();
    const m = plan.machine();
    if (m.states.len < 2 or m.action_count < 3 or m.action_count > 258) {
        return error.InvalidLatePlan;
    }
    const terminal = m.states.len - 1;
    for (m.states, 0..) |state, i| {
        if (state.view != 0 or state.sort != @intFromBool(i == terminal)) {
            return error.InvalidLatePlan;
        }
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

    pub fn join(left: Late, right: Late, proof: *const JoinIndex, scratch: []u8) !Late {
        const index = proof.index();
        for ([_]Late{ left, right }) |chunk| {
            const state = try run.view(chunk.plan.checked(), chunk.cut);
            if (!chunk.cut.identity.eql(index.id)) return error.WrongPlan;
            if (state.sort != 0) return error.Finished;
        }
        var pos = scratch.len;
        var q = right.cut.class;
        while (q != 0) : (q = index.parent[q]) {
            if (pos == 0) return error.InsufficientScratch;
            pos -= 1;
            scratch[pos] = index.label[q];
        }
        var result = left;
        for (scratch[pos..]) |letter| try result.push(@fromBackingInt(@intCast(letter)));
        return result;
    }

    pub fn freeze(self: Late, out: []u8) ![]const u8 {
        return run.freeze(self.plan.checked(), self.cut, out);
    }

    pub fn restore(plan: *const LatePlan, bytes: []const u8) !Late {
        return .{ .plan = plan, .cut = try run.restore(plan.checked(), bytes) };
    }
};

pub const JoinIdentity = struct { identity: check.Identity };

pub const JoinedPlan = struct {
    plan: *const LatePlan,
    index: *const JoinIndex,

    pub fn deinit(self: JoinedPlan) void {
        self.index.deinit();
        self.plan.deinit();
    }
};

pub fn admitLateJoin(
    alloc: Allocator,
    bytes: []const u8,
    expected: JoinIdentity,
    limits: check.Limits,
    budget: *Limits,
) !JoinedPlan {
    try budget.charge(0);
    // A promised join must visit every open row. Two root pushes,
    // one parent initialization and six pushes per row. The actual
    // debits stay in prepareJoin so a failed decode spends no index work.
    const work_rows = (budget.max_work -| 2) / (1 + Index.pushes_per_row);
    const rows: usize = @intCast(@min(Index.capacity(budget), work_rows));
    if (rows == 0) return error.Exhausted;
    const checked = try check.admitWithin(
        alloc,
        bytes,
        expected.identity,
        limits,
        rows + 1,
    );
    const plan = try asLate(checked);
    errdefer plan.deinit();
    return .{ .plan = plan, .index = try plan.prepareJoin(alloc, budget) };
}

pub const Guest = @import("guest.zig").Guest;
pub const Dialog = @import("guest.zig").Dialog;
pub const Protected = @import("protected.zig").Protected;
pub const Capacity = @import("guest.zig").Capacity;

pub const Periodic = struct {
    const c = d.context.periodic;
    cells: []const c.Cell,
    state: u32,

    pub const Observation = union(c.Step) { up, down, ret, read: u8 };

    pub const Conversion = struct {
        cells: []const c.Cell,
        cursors: []u32,

        pub fn init(
            cells: []const c.Cell,
            table: d.context.Refinement,
            old: u64,
            storage: []u32,
        ) !Conversion {
            const row = try table.fiber(old);
            if (row.len > storage.len) return error.NoSpace;
            for (row) |pair| {
                if (pair.target >= cells.len or pair.target >= c.none) return error.InvalidMachine;
            }
            const cursors = storage[0..row.len];
            for (cursors, row) |*id, pair| id.* = @intCast(pair.target);
            return .{ .cells = cells, .cursors = cursors };
        }

        pub fn resolve(self: Conversion, label: ?u32) !Periodic {
            if (label) |i| {
                if (self.cursors.len == 1 or i >= self.cursors.len) return error.InvalidLabel;
                const id = self.cursors[i];
                if (id == c.none) return error.InconsistentObservation;
                return .{ .cells = self.cells, .state = id };
            }
            var unique: u32 = c.none;
            for (self.cursors) |id| {
                if (id == c.none) continue;
                if (unique != c.none and unique != id) return error.MissingSupport;
                unique = id;
            }
            if (unique == c.none) return error.InconsistentObservation;
            return .{ .cells = self.cells, .state = unique };
        }

        fn next(self: Conversion, id: u32, fact: Observation) !u32 {
            if (id == c.none) return c.none;
            var target = Periodic{ .cells = self.cells, .state = id };
            if (try target.step(fact)) |read| {
                if (read != fact.read) return c.none;
            }
            return target.state;
        }

        pub fn follow(self: Conversion, fact: Observation) !void {
            var possible = false;
            for (self.cursors) |id| {
                if (try self.next(id, fact) != c.none) possible = true;
            }
            if (!possible) return error.InconsistentObservation;
            for (self.cursors) |*id| id.* = try self.next(id.*, fact);
        }
    };

    pub fn step(self: *Periodic, action: c.Step) !?u8 {
        if (self.state >= self.cells.len) return error.InvalidMachine;
        const row = self.cells[self.state];
        const next = switch (action) {
            .read => return row.read,
            .up => row.up,
            .down => row.down,
            .ret => row.ret,
        };
        if (next == c.none) return error.Refused;
        if (next >= self.cells.len) return error.InvalidMachine;
        self.state = next;
        return null;
    }
};
