const std = @import("std");

pub const Bound = union(enum) {
    finite: u16,
    unlimited,

    fn exhausted(self: Bound) bool {
        return self == .finite and self.finite == 0;
    }

    fn spend(self: *Bound) void {
        switch (self.*) {
            .finite => |*n| {
                std.debug.assert(n.* > 0);
                n.* -= 1;
            },
            .unlimited => {},
        }
    }
};

pub const Terms = struct {
    sealed: Bound,
    open: Bound,
    phase: enum { sealed, open } = .sealed,

    pub fn horizon(self: Terms) ?u32 {
        if (self.open == .unlimited) return null;
        const h: u32 = self.open.finite;
        if (h == 0 or self.phase == .open) return h;
        if (self.sealed == .unlimited) return null;
        return self.sealed.finite + h;
    }
};

const Literal = struct {
    n: u32 = 0,

    fn odd(self: Literal) bool {
        return self.n % 2 != 0;
    }

    fn up(self: *Literal, _: Terms, owed: usize) !void {
        if (self.n >= std.math.maxInt(u32) - owed) return error.Overflow;
        self.n += 1;
    }

    fn compensate(self: *Literal, _: Terms) void {
        self.n += 1;
    }

    fn enter(self: *Literal, _: Terms) bool {
        const owe = self.n == 0;
        self.n -|= 1;
        return owe;
    }
};

const Reduced = union(enum) {
    exact: u32,
    tail: bool,

    fn project(n: u32, terms: Terms) Reduced {
        if (terms.horizon()) |h| {
            if (n >= h) return .{ .tail = n % 2 != 0 };
        }
        return .{ .exact = n };
    }

    fn odd(self: Reduced) bool {
        return switch (self) {
            .exact => |n| n % 2 != 0,
            .tail => |bit| bit,
        };
    }

    fn up(self: *Reduced, terms: Terms, owed: usize) !void {
        self.* = switch (self.*) {
            .exact => |n| blk: {
                if (terms.horizon() == null and n >= std.math.maxInt(u32) - owed) {
                    return error.Overflow;
                }
                break :blk project(n + 1, terms);
            },
            .tail => |bit| .{ .tail = !bit },
        };
    }

    fn compensate(self: *Reduced, terms: Terms) void {
        self.* = switch (self.*) {
            .exact => |n| project(n + 1, terms),
            .tail => |bit| .{ .tail = !bit },
        };
    }

    fn enter(self: *Reduced, next: Terms) bool {
        switch (self.*) {
            .tail => |*bit| {
                bit.* = !bit.*;
                return false;
            },
            .exact => |n| {
                self.* = project(n -| 1, next);
                return n == 0;
            },
        }
    }
};

pub const Full = Service(Literal);
pub const Compact = Service(Reduced);

fn Service(comptime Cell: type) type {
    return struct {
        const Self = @This();
        terms: Terms,
        cell: Cell,
        pending: [64]bool = @splat(false),
        depth: usize = 0,
        owed: usize = 0,
        visitors: usize = 0,
        scoped: usize = 0,

        pub fn init(terms: Terms) Self {
            return .{
                .terms = terms,
                .cell = if (Cell == Literal) .{} else Reduced.project(0, terms),
            };
        }

        pub fn port(self: *Self) *Port {
            return @ptrCast(self);
        }

        fn access(self: *Self) !void {
            if (self.terms.phase == .sealed and self.depth != 0) return error.Masked;
        }

        fn enterFrame(self: *Self) !void {
            try self.access();
            const budget = switch (self.terms.phase) {
                .sealed => &self.terms.sealed,
                .open => &self.terms.open,
            };
            if (budget.exhausted()) return error.Exhausted;
            if (self.depth == self.pending.len) return error.NoSpace;
            budget.spend();
            const owe = self.cell.enter(self.terms);
            self.pending[self.depth] = owe;
            self.depth += 1;
            if (owe) self.owed += 1;
        }

        pub fn begin(self: *Self) !void {
            try self.access();
            if (self.visitors != 0 or self.scoped != 0) return error.Busy;
            return self.enterFrame();
        }

        fn unwind(self: *Self) void {
            std.debug.assert(self.depth > 0);
            self.depth -= 1;
            if (self.pending[self.depth]) {
                self.owed -= 1;
                self.cell.compensate(self.terms);
            }
            self.pending[self.depth] = false;
        }

        pub fn finish(self: *Self) !void {
            if (self.visitors != 0 or self.scoped != 0) return error.Busy;
            if (self.depth == 0) return error.NoCallback;
            self.unwind();
        }

        pub const Port = opaque {
            fn owner(self: *Port) *Self {
                return @ptrCast(@alignCast(self));
            }

            pub fn up(self: *Port) !void {
                const s = self.owner();
                try s.access();
                try s.cell.up(s.terms, s.owed);
            }

            pub fn sealed(self: *Port) !bool {
                const s = self.owner();
                try s.access();
                return s.terms.phase == .sealed;
            }

            pub fn upgrade(self: *Port) !void {
                const s = self.owner();
                try s.access();
                if (s.depth != 0 or s.visitors != 0) return error.Busy;
                if (s.terms.phase == .open) return error.AlreadyOpen;
                s.terms.phase = .open;
                s.terms.sealed = .{ .finite = 0 };
                if (Cell == Reduced and s.cell == .exact) {
                    s.cell = Reduced.project(s.cell.exact, s.terms);
                }
            }

            pub fn visit(self: *Port, k: anytype) !void {
                const s = self.owner();
                try s.access();
                if (s.visitors == 64) return error.NoSpace;
                s.visitors += 1;
                defer s.visitors -= 1;
                try k.call(self);
                if (s.cell.odd()) try k.call(self);
            }

            pub fn down(self: *Port, k: anytype) !void {
                const s = self.owner();
                try s.enterFrame();
                s.scoped += 1;
                defer {
                    s.scoped -= 1;
                    s.unwind();
                }
                try k.call(self);
            }

            pub fn toggle(self: *Port) !bool {
                var k = Toggle{};
                try self.visit(&k);
                return k.bit;
            }
        };
    };
}

const Toggle = struct {
    bit: bool = false,

    pub fn call(self: *Toggle, _: anytype) !void {
        self.bit = !self.bit;
    }
};

const Inspect = struct {
    bit: bool = false,

    pub fn call(self: *Inspect, port: anytype) !void {
        self.bit = try port.toggle();
    }
};

pub const Blank = struct {
    pub fn call(_: Blank, _: anytype) !void {}
};

pub const Count = u384;

pub const Client = union(enum) {
    parity,
    inside: struct { sealed: Count, open: Count },

    pub fn separate(terms: Terms, a: Count, b: Count) ?Client {
        if (a == b) return null;
        if (a % 2 != b % 2) return .parity;
        const j = @min(a, b);
        const sealed: Count = if (terms.phase == .open) 0 else switch (terms.sealed) {
            .finite => |d| @min(j, d),
            .unlimited => j,
        };
        if (terms.open == .finite and j - sealed >= terms.open.finite) return null;
        return .{ .inside = .{ .sealed = sealed, .open = j - sealed } };
    }

    pub fn replay(self: Client, port: anytype) !bool {
        if (self == .parity) return port.toggle();
        const calls = self.inside;
        if (calls.sealed > 64 or calls.open > 64) return error.ReplayLimit;
        const sealed = try port.sealed();
        if (!sealed and calls.sealed != 0) return error.WrongPhase;
        for (0..@intCast(calls.sealed)) |_| try port.down(Blank{});
        if (sealed) try port.upgrade();
        for (0..@intCast(calls.open)) |_| try port.down(Blank{});
        var k = Inspect{};
        try port.down(&k);
        return k.bit;
    }

    pub fn verify(self: Client, terms: Terms, a: Count, b: Count) ![2]bool {
        var values = [2]Count{ a, b };
        if (self == .inside) {
            const calls = self.inside;
            if (terms.phase == .open and calls.sealed != 0) return error.WrongPhase;
            if (terms.sealed == .finite and calls.sealed > terms.sealed.finite)
                return error.Exhausted;
            if (terms.open == .finite and calls.open >= terms.open.finite)
                return error.Exhausted;
            for (&values) |*n| {
                n.* = blanks(n.*, calls.sealed);
                n.* = blanks(n.*, calls.open);
                n.* -|= 1;
            }
        }
        const bits = [2]bool{ values[0] % 2 == 0, values[1] % 2 == 0 };
        if (bits[0] == bits[1]) return error.Indistinguishable;
        return bits;
    }

    fn blanks(n: Count, k: Count) Count {
        return if (k <= n) n - k else (k - n) % 2;
    }
};
