pub const Order = enum { payload, joint };

pub const SupportTable = struct {
    labels: []align(1) const u32,
    columns: usize,
    answers: []align(1) const ?u32,

    pub fn encode(self: SupportTable, row: usize) !u32 {
        if (row >= self.labels.len) return error.InvalidRow;
        return self.labels[row];
    }

    pub fn decode(self: SupportTable, message: u32, side: usize) !u32 {
        if (side >= self.columns) return error.InvalidColumn;
        if (message >= self.answers.len / self.columns) return error.InvalidMessage;
        const index = @as(usize, message) * self.columns + side;
        return self.answers[index] orelse error.UnreachableInput;
    }
};

pub const Witness = struct {
    rows: usize,
    path: []align(1) const u32,
    column: usize,

    pub fn encode(self: Witness, step: usize, row: usize) !u32 {
        const std = @import("std");
        if (step >= self.path.len -| 1) return error.InvalidStep;
        if (row >= self.rows) return error.InvalidRow;
        const id = std.math.cast(u32, row) orelse return error.InvalidRow;
        return if (id == self.path[step + 1]) self.path[step] else id;
    }
};

pub const SupportResult = union(enum) { least, no_least: Witness };

/// Images of one reachable history under the old and requested observations.
pub const Pair = struct { old: u64, target: u64 };

/// Borrowed from a checked solution. Labels are local to an old observation.
pub const Refinement = struct {
    image: []align(1) const Pair,
    old_count: usize,
    joint_count: usize,
    alphabet: usize,

    const Limits = @import("root.zig").DerivationLimits;

    /// One logical probe per midpoint, including the matching entry.
    pub fn find(image: []align(1) const Pair, pair: Pair, available: *u64) !usize {
        var lo: usize = 0;
        var hi = image.len;
        while (lo < hi) {
            if (available.* == 0) return error.Exhausted;
            available.* -= 1;
            const i = lo + (hi - lo) / 2;
            const entry = image[i];
            if (entry.old == pair.old and entry.target == pair.target) return i;
            if (entry.old > pair.old or (entry.old == pair.old and entry.target > pair.target))
                hi = i
            else
                lo = i + 1;
        }
        return error.InvalidCertificate;
    }

    pub const CheckWork = struct {
        replay: u64,
        prepaid_probes: ?u64 = null,
    };

    /// The image fixes the cost of replay but the depth of a repeated
    /// lookup depends on which pair repeats. Price the actual searches
    /// only when the budget cannot cover every possible depth.
    pub fn admitCheck(
        source: []const Pair,
        image: []align(1) const Pair,
        limits: *Limits,
    ) !CheckWork {
        const std = @import("std");
        try limits.charge(0);
        const entries = image.len;
        if (entries == 0 or entries > source.len) return error.InvalidCertificate;
        if (entries > std.math.maxInt(u32)) return error.Exhausted;
        const depth: u64 = 1 + @as(u64, std.math.log2_int(usize, entries));
        const replay = 5 * depth + 1;
        // Every image entry must be found at least once. Midpoint search
        // fills each level except possibly the last. Only the extra
        // occurrences can vary from one probe to the full depth.
        const m: u64 = entries;
        const fixed = m * (2 + replay);
        const distinct = depth * (m + 1) + 1 - (@as(u64, 1) << @intCast(depth));
        const common = fixed + distinct;
        const extra = source.len - entries;
        if (common > limits.max_work or extra > limits.max_work - common) return error.Exhausted;
        if (extra > (limits.max_work - common) / depth) {
            // Debit probes as we go, even if a later allocation fails.
            // A missing pair ends the proof before any rank replay.
            const before = limits.max_work;
            for (source) |pair| {
                try limits.charge(0);
                _ = try find(image, pair, &limits.max_work);
            }
            if (limits.max_work < fixed) return error.Exhausted;
            return .{ .replay = replay, .prepaid_probes = before - limits.max_work };
        }
        return .{ .replay = replay };
    }

    fn bound(self: Refinement, old: u64, upper: bool) usize {
        var lo: usize = 0;
        var hi = self.image.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const key = self.image[mid].old;
            if (key < old or (upper and key == old)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub fn fiber(self: Refinement, old: u64) ![]align(1) const Pair {
        const start = self.bound(old, false);
        if (start == self.image.len or self.image[start].old != old) return error.UnreachableInput;
        return self.image[start..self.bound(old, true)];
    }

    pub fn width(self: Refinement, old: u64) !usize {
        return (try self.fiber(old)).len;
    }

    /// A withdrawn observation can be omitted exactly on singleton fibers.
    pub fn save(self: Refinement, old: u64, target: ?u64) !?u32 {
        const row = try self.fiber(old);
        const value = target orelse {
            if (row.len == 1) return null;
            return error.MissingSupport;
        };
        var lo: usize = 0;
        var hi = row.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (row[mid].target < value) lo = mid + 1 else hi = mid;
        }
        if (lo == row.len or row[lo].target != value) return error.UnreachableInput;
        if (row.len == 1) return null;
        return @intCast(lo);
    }

    pub fn resolve(self: Refinement, old: u64, label: ?u32) !u64 {
        const row = try self.fiber(old);
        if (row.len == 1) {
            if (label != null) return error.InvalidLabel;
            return row[0].target;
        }
        const index = label orelse return error.MissingSupport;
        if (index >= row.len) return error.InvalidLabel;
        return row[index].target;
    }
};

/// R, S and D occupy successive bits. Credits are a bound on expenditure
/// along one execution, including a charged denial.
pub const Bundle = struct {
    grants: u3,
    credits: u32,

    pub fn fits(self: Bundle, available: Bundle) bool {
        return self.grants & available.grants == self.grants and self.credits <= available.credits;
    }
};

pub const Decision = struct {
    pub const Actor = enum { source, site };
    actor: Actor,
    disclosed: bool,
    lanes: [4]u1,
    beliefs: [4]u4,

    fn view(self: Decision, own: u1, other: ?u1) !usize {
        if (self.disclosed != (other != null)) return error.InvalidObservation;
        return if (other) |bit| 2 * @as(usize, own) + bit else own;
    }

    /// Bit 2*f + d denotes one possible joint history in this local view.
    pub fn belief(self: Decision, own: u1, other: ?u1) !u4 {
        return self.beliefs[try self.view(own, other)];
    }

    pub fn choose(self: Decision, own: u1, other: ?u1) !u1 {
        return self.lanes[try self.view(own, other)];
    }
};

pub const Route = struct {
    pub const First = enum { local, read, delegate, send };
    first: First,
    need: Bundle,
    accept: Decision,
    denied: ?Decision = null,
    initial_cost: u16,

    pub fn charge(self: Route, denied: bool) !u32 {
        if (!denied) return self.initial_cost;
        if (self.denied == null) return error.UnexpectedDenial;
        return self.need.credits;
    }
};

fn List(comptime T: type) type {
    return struct {
        // Three direct choices and a read with up to three denial continuations.
        entries: [6]T = undefined,
        len: usize = 0,

        pub fn items(self: *const @This()) []const T {
            return self.entries[0..self.len];
        }

        fn append(self: *@This(), item: T) void {
            self.entries[self.len] = item;
            self.len += 1;
        }
    };
}

pub const Menu = List(Route);
pub const Minima = List(Bundle);

pub const Routes = struct {
    programs: Menu,

    /// Select the public route before either participant inspects a bit.
    pub fn offers(self: *const Routes, available: Bundle) Menu {
        var menu = Menu{};
        for (self.programs.items()) |route| {
            if (route.need.fits(available)) menu.append(route);
        }
        return menu;
    }

    /// Compare the complete guarantees independently of any one budget.
    pub fn minima(self: *const Routes) Minima {
        var result = Minima{};
        const routes = self.programs.items();
        outer: for (routes, 0..) |candidate, i| {
            for (routes, 0..) |other, j| {
                if (other.need.fits(candidate.need) and
                    (j < i or !candidate.need.fits(other.need)))
                {
                    continue :outer;
                }
            }
            result.append(candidate.need);
        }
        return result;
    }
};

pub const LocalChoice = struct {
    disclosed: bool,
    actions: [4]?u1 = @splat(null),

    pub fn choose(self: LocalChoice, own: u1, disclosed: ?u1) !u1 {
        if (self.disclosed != (disclosed != null)) return error.InvalidObservation;
        const view: usize = if (disclosed) |x| 2 * @as(usize, own) + x else own;
        return self.actions[view] orelse error.InvalidObservation;
    }
};

pub const calls = @import("calls.zig");

pub const periodic = @import("periodic.zig");
