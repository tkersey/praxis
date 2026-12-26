const std = @import("std");

pub const Error = error{
    IndexMismatch,
    InvalidArrow,
    InvalidInput,
    InvalidArity,
    UnknownWorld,
    NoCoverage,
    UnsupportedHom,
    Inconclusive,
};

pub const Carrier = struct {
    id: u32,
    size: u8,

    fn eql(a: Carrier, b: Carrier) bool {
        return a.id == b.id and a.size == b.size;
    }
};

pub const Hom = struct {
    from: Carrier,
    to: Carrier,

    pub fn count(self: Hom) Error!u8 {
        var size: u16 = 1;
        for (0..self.from.size) |_| {
            size *= self.to.size;
            if (size > 64) return error.UnsupportedHom;
        }
        return @intCast(size);
    }

    pub fn eql(a: Hom, b: Hom) bool {
        return a.from.eql(b.from) and a.to.eql(b.to);
    }

    pub fn apply(self: Hom, arrow: u8, input: u8) Error!u8 {
        if (arrow >= try self.count()) return error.InvalidArrow;
        if (input >= self.from.size) return error.InvalidInput;
        return self.digit(arrow, input);
    }

    fn digit(self: Hom, arrow: u8, input: u8) u8 {
        var value = arrow;
        for (input + 1..self.from.size) |_| value /= self.to.size;
        return value % self.to.size;
    }
};

fn bit(id: u8) u64 {
    return @as(u64, 1) << @intCast(id);
}

fn all(size: u8) u64 {
    return if (size == 64) std.math.maxInt(u64) else bit(size) - 1;
}

fn take(mask: *u64) u8 {
    const id = @ctz(mask.*);
    mask.* &= mask.* - 1;
    return id;
}

pub const Family = struct {
    hom: Hom,
    mask: u64,

    pub fn init(hom: Hom, mask: u64) Error!Family {
        const f: Family = .{ .hom = hom, .mask = mask };
        try f.check();
        return f;
    }

    fn check(self: Family) Error!void {
        if (self.mask & ~all(try self.hom.count()) != 0) return error.InvalidArrow;
    }

    pub fn subset(self: Family, other: Family) Error!bool {
        if (!self.hom.eql(other.hom)) return error.IndexMismatch;
        try self.check();
        try other.check();
        return self.mask & ~other.mask == 0;
    }
};

pub const Composition = struct {
    inner: Hom,
    outer: Hom,
    result: Hom,
    ids: [64][64]u8,

    pub fn init(inner: Hom, outer: Hom) Error!Composition {
        if (!inner.to.eql(outer.from)) return error.IndexMismatch;
        const result: Hom = .{ .from = inner.from, .to = outer.to };
        const rows = try outer.count();
        const cols = try inner.count();
        _ = try result.count();
        var table: Composition = .{
            .inner = inner,
            .outer = outer,
            .result = result,
            .ids = undefined,
        };
        for (0..rows) |q| {
            for (0..cols) |p| {
                var id: u8 = 0;
                for (0..inner.from.size) |input| {
                    const b = inner.digit(@intCast(p), @intCast(input));
                    id = id * outer.to.size + outer.digit(@intCast(q), b);
                }
                table.ids[q][p] = id;
            }
        }
        return table;
    }

    pub fn compose(self: *const Composition, q: Family, p: Family) Error!Family {
        if (!self.inner.eql(p.hom) or !self.outer.eql(q.hom)) return error.IndexMismatch;
        try q.check();
        try p.check();
        var result: u64 = 0;
        var rows = q.mask;
        while (rows != 0) {
            const row = take(&rows);
            var cols = p.mask;
            while (cols != 0) result |= bit(self.ids[row][take(&cols)]);
        }
        return .{ .hom = self.result, .mask = result };
    }

    pub fn ran(self: *const Composition, p: Family, s: Family) Error!Family {
        return self.adjoint(.inner, p, s);
    }

    pub fn rift(self: *const Composition, q: Family, s: Family) Error!Family {
        return self.adjoint(.outer, q, s);
    }

    fn adjoint(
        self: *const Composition,
        comptime side: enum { inner, outer },
        fixed: Family,
        goal: Family,
    ) Error!Family {
        const expected = if (side == .inner) self.inner else self.outer;
        const free = if (side == .inner) self.outer else self.inner;
        if (!expected.eql(fixed.hom) or !self.result.eql(goal.hom)) return error.IndexMismatch;
        try fixed.check();
        try goal.check();
        var result: u64 = 0;
        for (0..try free.count()) |x| {
            var others = fixed.mask;
            while (others != 0) {
                const y = take(&others);
                const id = if (side == .inner) self.ids[x][y] else self.ids[y][x];
                if (goal.mask & bit(id) == 0) break;
            } else result |= bit(@intCast(x));
        }
        return .{ .hom = free, .mask = result };
    }
};

pub const World = struct { prefix: u8, suffix: u8 };
pub const Order = enum { prefix_first, suffix_first };
pub const Solution = struct { family: Family, decomposition: ?Order };

pub const Problem = struct {
    prefix: Family,
    suffix: Family,
    goal: Family,

    pub fn hole(self: Problem) Error!Hom {
        const p = self.prefix.hom;
        const q = self.suffix.hom;
        if (!self.goal.hom.eql(.{ .from = p.from, .to = q.to })) return error.IndexMismatch;
        try self.prefix.check();
        try self.suffix.check();
        try self.goal.check();
        const x: Hom = .{ .from = p.to, .to = q.from };
        _ = try x.count();
        return x;
    }

    fn intermediate(self: Problem, order: Order) Hom {
        return switch (order) {
            .prefix_first => .{ .from = self.prefix.hom.to, .to = self.suffix.hom.to },
            .suffix_first => .{ .from = self.prefix.hom.from, .to = self.suffix.hom.from },
        };
    }

    pub fn eliminate(self: Problem, order: Order) Error!Family {
        const x = try self.hole();
        const mid = self.intermediate(order);
        switch (order) {
            .prefix_first => {
                const left = try Composition.init(self.prefix.hom, mid);
                const right = try Composition.init(x, self.suffix.hom);
                return right.rift(self.suffix, try left.ran(self.prefix, self.goal));
            },
            .suffix_first => {
                const right = try Composition.init(mid, self.suffix.hom);
                const left = try Composition.init(self.prefix.hom, x);
                return left.ran(self.prefix, try right.rift(self.suffix, self.goal));
            },
        }
    }

    fn cost(self: Problem, x: u32, order: Order) Error!u32 {
        const p: u32 = try self.prefix.hom.count();
        const q: u32 = try self.suffix.hom.count();
        const mid: u32 = try self.intermediate(order).count();
        return switch (order) {
            .prefix_first => mid * p + q * x,
            .suffix_first => q * mid + x * p,
        };
    }

    pub fn independent(self: Problem) Error!Solution {
        const x = try self.hole();
        const first = self.cost(try x.count(), .prefix_first) catch return self.direct();
        const second = self.cost(try x.count(), .suffix_first) catch return self.direct();
        const order: Order = if (first <= second) .prefix_first else .suffix_first;
        return .{ .family = try self.eliminate(order), .decomposition = order };
    }

    fn direct(self: Problem) Error!Solution {
        var search = try self.start(null, .{});
        return .{ .family = try search.advance(.{}), .decomposition = null };
    }

    pub fn joint(self: Problem, worlds: []const World) Error!Family {
        var search = try self.start(worlds, .{});
        return search.advance(.{});
    }

    pub fn start(self: Problem, worlds: ?[]const World, limits: Limits) Error!Search {
        const x = try self.hole();
        if (limits.bytes < @sizeOf(Search)) return error.Inconclusive;
        var pairs: [64]u64 = @splat(0);
        if (worlds) |allowed| {
            if (allowed.len == 0) return error.NoCoverage;
            if (allowed.len > limits.tuples or allowed.len > limits.work) return error.Inconclusive;
            for (allowed) |world| {
                if (world.prefix >= 64 or world.suffix >= 64 or
                    self.prefix.mask & bit(world.prefix) == 0 or
                    self.suffix.mask & bit(world.suffix) == 0) return error.UnknownWorld;
                pairs[world.prefix] |= bit(world.suffix);
            }
        } else {
            var p = self.prefix.mask;
            while (p != 0) pairs[take(&p)] = self.suffix.mask;
        }
        return .{ .problem = self, .pairs = pairs, .answer = .{ .hom = x, .mask = 0 } };
    }
};

pub const Limits = struct {
    bytes: usize = std.math.maxInt(usize),
    candidates: usize = std.math.maxInt(usize),
    tuples: usize = std.math.maxInt(usize),
    work: usize = std.math.maxInt(usize),

    fn spend(units: *usize) Error!void {
        if (units.* == 0) return error.Inconclusive;
        units.* -= 1;
    }
};

pub const Search = struct {
    problem: Problem,
    pairs: [64]u64,
    answer: Family,
    candidate: u8 = 0,
    prefix: u8 = 0,
    suffixes: u64 = 0,
    started: bool = false,
    active: bool = false,
    input: u8 = 0,
    composite: u8 = 0,

    pub fn advance(self: *Search, limits: Limits) Error!Family {
        if (limits.bytes < @sizeOf(Search)) return error.Inconclusive;
        var budget = limits;
        const size = try self.answer.hom.count();
        while (self.candidate < size) : (self.candidate += 1) {
            if (!self.started) {
                try Limits.spend(&budget.candidates);
                self.started = true;
                self.prefix = 0;
                self.suffixes = self.pairs[0];
            }
            while (self.prefix < self.pairs.len) {
                if (self.suffixes != 0) {
                    if (!try self.accepts(&budget)) break;
                    _ = take(&self.suffixes);
                } else {
                    self.prefix += 1;
                    if (self.prefix < self.pairs.len) self.suffixes = self.pairs[self.prefix];
                }
            } else self.answer.mask |= bit(self.candidate);
            self.started = false;
        }
        return self.answer;
    }

    fn accepts(self: *Search, budget: *Limits) Error!bool {
        if (!self.active) {
            try Limits.spend(&budget.tuples);
            self.input = 0;
            self.composite = 0;
            self.active = true;
        }
        const p = self.problem.prefix.hom;
        const q = self.problem.suffix.hom;
        while (self.input < p.from.size) : (self.input += 1) {
            try Limits.spend(&budget.work);
            const b = p.digit(self.prefix, self.input);
            const c = self.answer.hom.digit(self.candidate, b);
            self.composite = self.composite * q.to.size + q.digit(@ctz(self.suffixes), c);
        }
        self.active = false;
        return self.problem.goal.mask & bit(self.composite) != 0;
    }
};

pub const Projection = struct {
    source: Family,
    arity: u8,
    answer: Family,
    candidate: u8 = 0,
    subset: u8 = 0,
    witnesses: ?u64 = null,

    pub fn start(source: Family, arity: u8, limits: Limits) Error!Projection {
        try source.check();
        if (arity == 0 or arity > source.hom.from.size) return error.InvalidArity;
        if (limits.bytes < @sizeOf(Projection)) return error.Inconclusive;
        return .{
            .source = source,
            .arity = arity,
            .answer = .{ .hom = source.hom, .mask = 0 },
        };
    }

    pub fn advance(self: *Projection, limits: Limits) Error!Family {
        if (limits.bytes < @sizeOf(Projection)) return error.Inconclusive;
        const h = self.source.hom;
        if (h.to.size <= 1) {
            self.candidate = h.to.size;
            self.answer = self.source;
            return self.answer;
        }
        const size = try h.count();
        const end: u8 = @as(u8, 1) << @intCast(h.from.size);
        var budget = limits;
        while (self.candidate < size) : (self.candidate += 1) {
            if (self.subset == 0) {
                try Limits.spend(&budget.candidates);
                self.subset = 1;
            }
            while (self.subset < end) : (self.subset += 1) {
                if (@popCount(self.subset) != self.arity) continue;
                if (self.witnesses == null) {
                    try Limits.spend(&budget.tuples);
                    self.witnesses = self.source.mask;
                }
                const found = try self.match(&budget);
                self.witnesses = null;
                if (!found) break;
            } else self.answer.mask |= bit(self.candidate);
            self.subset = 0;
        }
        return self.answer;
    }

    fn match(self: *Projection, budget: *Limits) Error!bool {
        const h = self.source.hom;
        while (self.witnesses.? != 0) {
            try Limits.spend(&budget.work);
            const y = take(&self.witnesses.?);
            var inputs: u64 = self.subset;
            while (inputs != 0) {
                const input = take(&inputs);
                if (h.digit(y, input) != h.digit(self.candidate, input)) break;
            } else return true;
        }
        return false;
    }
};

pub fn closure(source: Family, arity: u8, limits: Limits) Error!Family {
    var projection = try Projection.start(source, arity, limits);
    return projection.advance(limits);
}
