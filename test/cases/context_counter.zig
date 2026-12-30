const std = @import("std");
const c = @import("oracle").counter;
const equal = std.testing.expectEqual;
const deep = std.testing.expectEqualDeep;
const expect = std.testing.expect;
const fails = std.testing.expectError;

fn finite(n: u16) c.Bound {
    return .{ .finite = n };
}

fn start(comptime Body: type, terms: c.Terms, n: usize) !Body {
    var service = Body.init(terms);
    for (0..n) |_| try service.port().up();
    return service;
}

fn replay(terms: c.Terms, n: usize, client: c.Client) !bool {
    var full = try start(c.Full, terms, n);
    var compact = try start(c.Compact, terms, n);
    const bit = try client.replay(full.port());
    try equal(bit, try client.replay(compact.port()));
    try deep(full.terms, compact.terms);
    try equal(0, full.depth);
    try equal(0, compact.depth);
    try equal(try full.port().toggle(), try compact.port().toggle());
    return bit;
}

fn questions(terms: c.Terms, n: usize) ![25]?bool {
    var answers: [25]?bool = @splat(null);
    answers[0] = try replay(terms, n, .parity);
    for (0..24) |s| {
        if (terms.sealed == .finite and s > terms.sealed.finite) break;
        for (0..24 - s) |o| {
            if (terms.open == .finite and o >= terms.open.finite) break;
            const bit = try replay(terms, n, .{ .inside = .{ .sealed = s, .open = o } });
            const answer = &answers[1 + s + o];
            if (answer.*) |previous| try equal(previous, bit);
            answer.* = bit;
        }
    }
    for (answers[1..], 0..) |answer, i| {
        try equal(i < (terms.horizon() orelse 24), answer != null);
    }
    return answers;
}

test "§13.4 the legal clients separate exactly the promised counter pairs" {
    const ds = [_]c.Bound{ finite(0), finite(1), finite(2), finite(5), finite(11), .unlimited };
    const hs = [_]c.Bound{ finite(0), finite(1), finite(2), finite(6), .unlimited };
    var pairs: usize = 0;
    var separated: usize = 0;
    for (ds) |d| {
        for (hs) |h| {
            const terms = c.Terms{ .sealed = d, .open = h };
            var signatures: [24][25]?bool = undefined;
            for (&signatures, 0..) |*row, n| row.* = try questions(terms, n);
            for (0..24) |a| {
                const left = try start(c.Compact, terms, a);
                for (a + 1..24) |b| {
                    pairs += 1;
                    const right = try start(c.Compact, terms, b);
                    const client = c.Client.separate(terms, a, b);
                    try equal(!std.meta.eql(signatures[a], signatures[b]), client != null);
                    try equal(!std.meta.eql(left.cell, right.cell), client != null);
                    if (client) |script| {
                        const bits = try script.verify(terms, a, b);
                        try equal(bits[0], try replay(terms, a, script));
                        try equal(bits[1], try replay(terms, b, script));
                        separated += 1;
                    }
                }
            }
        }
    }
    try equal(8_280, pairs);
    try equal(6_429, separated);
}

const Row = struct {
    values: [66]bool = @splat(false),
    len: usize = 2,

    fn at(self: *const Row, n: usize) bool {
        const start_ray = self.len - 2;
        if (n < start_ray) return self.values[n];
        return self.values[start_ray + (n - start_ray) % 2];
    }

    fn prepend(self: *Row, bit: bool) void {
        std.debug.assert(self.len < self.values.len);
        std.mem.copyBackwards(bool, self.values[1..][0..self.len], self.values[0..self.len]);
        self.values[0] = bit;
        self.len += 1;
        while (self.len > 2 and self.values[self.len - 1] == self.values[self.len - 3])
            self.len -= 1;
    }
};

test "§8.2 periodic question rows agree with concrete callbacks through horizon 64" {
    var row = Row{};
    row.values[1] = true;
    var trimmed = row;
    trimmed.prepend(true);
    try equal(2, trimmed.len);
    var signatures: [68]u128 = @splat(0);
    for (0..65) |h| {
        const terms = c.Terms{ .phase = .open, .sealed = finite(0), .open = finite(@intCast(h)) };
        const question: c.Client = if (h == 0) .parity else .{
            .inside = .{ .sealed = 0, .open = h - 1 },
        };
        if (h != 0) row.prepend(row.at(if (h == 1) 0 else 1));
        try equal(h + 2, row.len);
        for (&signatures, 0..) |*signature, n| {
            const parity = row.at(n);
            try equal(!parity, try replay(terms, n, question));
            signature.* = signature.* << 1 | @intFromBool(parity);
            for (0..n) |m| {
                try equal(m >= h and m % 2 == n % 2, signatures[m] == signature.*);
            }
        }
    }
}

test "§8.2 compressed lower witnesses count blanks without unrolling the schedule" {
    const huge: c.Count = comptime std.math.pow(c.Count, 10, 100);
    const sealed = c.Terms{ .sealed = .unlimited, .open = finite(1) };
    const all = c.Client.separate(sealed, huge, huge + 2).?;
    try equal(huge, all.inside.sealed);
    try equal(0, all.inside.open);
    try equal([_]bool{ true, false }, try all.verify(sealed, huge, huge + 2));
    var limited = c.Full.init(sealed);
    try fails(error.ReplayLimit, all.replay(limited.port()));
    try deep(c.Full.init(sealed), limited);
    const mixed = c.Terms{ .sealed = finite(2), .open = .unlimited };
    const both = c.Client.separate(mixed, huge, huge + 2).?;
    try equal(2, both.inside.sealed);
    try equal(huge - 2, both.inside.open);
    try equal([_]bool{ false, true }, try both.verify(mixed, huge + 2, huge));
    try fails(error.Exhausted, all.verify(mixed, huge, huge + 2));
    const opened = c.Terms{ .phase = .open, .sealed = finite(0), .open = .unlimited };
    try fails(error.WrongPhase, both.verify(opened, huge, huge + 2));
    const just_open = c.Client.separate(opened, huge, huge + 2).?;
    try equal(huge, just_open.inside.open);
    try equal([_]bool{ true, false }, try just_open.verify(opened, huge, huge + 2));
    var short = just_open;
    short.inside.open -= 1;
    try fails(error.Indistinguishable, short.verify(opened, huge, huge + 2));
}

const Mutate = struct {
    calls: usize = 0,

    pub fn call(self: *Mutate, port: anytype) !void {
        try fails(error.Busy, port.upgrade());
        try port.up();
        self.calls += 1;
    }
};

test "§8.1 visit consults the cell after its first callback" {
    inline for (.{ c.Full, c.Compact }) |Body| {
        const terms = c.Terms{ .sealed = finite(2), .open = finite(1) };
        var service = Body.init(terms);
        var k = Mutate{};
        try service.port().visit(&k);
        try equal(2, k.calls);
        try expect(try service.port().toggle());
        try service.port().up();
        k.calls = 0;
        try service.port().visit(&k);
        try equal(1, k.calls);
        try expect(try service.port().toggle());
        try deep(terms, service.terms);
    }
}

fn Mask(comptime Body: type) type {
    return struct {
        alias: *Body.Port,
        other: *Body.Port,

        pub fn call(self: @This(), port: *Body.Port) !void {
            try fails(error.Masked, port.toggle());
            try fails(error.Masked, self.alias.up());
            try fails(error.Masked, self.alias.upgrade());
            try fails(error.Masked, self.alias.down(c.Blank{}));
            try self.other.up();
        }
    };
}

test "§8.1 sealed callbacks mask the service through aliases and leave others usable" {
    inline for (.{ c.Full, c.Compact }) |Body| {
        const terms = c.Terms{ .sealed = .unlimited, .open = finite(0) };
        var first = Body.init(terms);
        var second = Body.init(terms);
        const alias = first.port();
        try first.port().down(Mask(Body){ .alias = alias, .other = second.port() });
        try expect(!try second.port().toggle());
        try expect(!try alias.toggle());
        try alias.down(c.Blank{});
        try expect(try alias.toggle());
        try deep(terms, first.terms);
        try alias.upgrade();
        try deep(finite(0), first.terms.sealed);
        const after = first;
        try fails(error.AlreadyOpen, alias.upgrade());
        try fails(error.Exhausted, alias.down(c.Blank{}));
        try deep(after, first);
    }
}

test "§8.1 a parked open decrement compensates the value its callback leaves" {
    inline for (.{ c.Full, c.Compact }) |Body| {
        var service = Body.init(.{ .sealed = .unlimited, .open = finite(1) });
        const port = service.port();
        try port.upgrade();
        try service.begin();
        try port.up();
        try expect(!try port.toggle());
        const parked = service;
        try fails(error.Busy, port.upgrade());
        try fails(error.Exhausted, port.down(c.Blank{}));
        try deep(parked, service);
        try service.finish();
        try expect(try port.toggle());
        try fails(error.NoCallback, service.finish());
    }
}

test "§8.1 nested callbacks spend at entry and return in stack order" {
    inline for (.{ c.Full, c.Compact }) |Body| {
        var service = Body.init(.{ .sealed = finite(1), .open = finite(2) });
        const port = service.port();
        try port.down(c.Blank{});
        try fails(error.Exhausted, port.down(c.Blank{}));
        try port.upgrade();
        try service.begin();
        try deep(finite(1), service.terms.open);
        try service.begin();
        try deep(finite(0), service.terms.open);
        try port.up();
        try service.finish();
        try expect(try port.toggle());
        try service.finish();
        try expect(try port.toggle());
        try fails(error.Exhausted, port.down(c.Blank{}));
    }
}

test "§8.1 external Port adapters and failing callbacks keep counter invariants intact" {
    const Adapter = struct {
        inner: *c.Full.Port,

        pub fn sealed(self: @This()) !bool {
            return self.inner.sealed();
        }

        pub fn upgrade(self: @This()) !void {
            return self.inner.upgrade();
        }

        pub fn toggle(self: @This()) !bool {
            return self.inner.toggle();
        }

        pub fn down(self: @This(), k: anytype) !void {
            return self.inner.down(k);
        }
    };
    const Abort = struct {
        pub fn call(_: @This(), port: anytype) !void {
            try port.up();
            return error.Abort;
        }
    };
    var svc = try start(c.Full, .{ .sealed = finite(1), .open = finite(2) }, 2);
    const adapter = Adapter{ .inner = svc.port() };
    const witness = c.Client{ .inside = .{ .sealed = 1, .open = 1 } };
    try expect(try witness.replay(adapter));
    try equal(0, svc.depth);
    inline for (.{ c.Full, c.Compact }) |Body| {
        var open_svc = Body.init(.{ .phase = .open, .sealed = finite(0), .open = finite(1) });
        try fails(error.Abort, open_svc.port().down(Abort{}));
        try equal(0, open_svc.depth);
        try equal(0, open_svc.owed);
        try fails(error.AlreadyOpen, open_svc.port().upgrade());
        try expect(try open_svc.port().toggle());
    }
}

test "§8.1 re-entrant parked begin and finish are rejected during visit and down" {
    inline for (.{ c.Full, c.Compact }) |Body| {
        const VisitGuard = struct {
            svc: *Body,
            calls: usize = 0,

            pub fn call(self: *@This(), _: *Body.Port) !void {
                try fails(error.Busy, self.svc.begin());
                try fails(error.Busy, self.svc.finish());
                self.calls += 1;
            }
        };
        const DownGuard = struct {
            svc: *Body,
            sealed_mode: bool,

            pub fn call(self: @This(), _: *Body.Port) !void {
                const expected_begin = if (self.sealed_mode) error.Masked else error.Busy;
                try fails(expected_begin, self.svc.begin());
                try fails(error.Busy, self.svc.finish());
            }
        };
        var sealed_svc = Body.init(.{ .sealed = .unlimited, .open = finite(0) });
        var vg = VisitGuard{ .svc = &sealed_svc };
        try sealed_svc.port().visit(&vg);
        try equal(1, vg.calls);
        try sealed_svc.port().down(DownGuard{ .svc = &sealed_svc, .sealed_mode = true });
        try equal(0, sealed_svc.depth);

        var open_svc = Body.init(.{ .phase = .open, .sealed = finite(0), .open = finite(3) });
        try open_svc.begin();
        try open_svc.port().up();
        try open_svc.port().down(DownGuard{ .svc = &open_svc, .sealed_mode = false });
        try equal(1, open_svc.depth);
        try equal(1, open_svc.owed);
        try open_svc.finish();
        try equal(0, open_svc.depth);
        try equal(0, open_svc.owed);
        try expect(!try open_svc.port().toggle());
    }
}

test "§8.1 nested horizon-64 exhaustion precedes internal stack capacity refusal" {
    inline for (.{ c.Full, c.Compact }) |Body| {
        var exact = Body.init(.{ .phase = .open, .sealed = finite(0), .open = finite(64) });
        for (0..64) |_| try exact.begin();
        try fails(error.Exhausted, exact.begin());
        try fails(error.Exhausted, exact.port().down(c.Blank{}));
        for (0..64) |_| try exact.finish();

        var wider = Body.init(.{ .phase = .open, .sealed = finite(0), .open = finite(65) });
        for (0..64) |_| try wider.begin();
        try fails(error.NoSpace, wider.begin());
        try deep(finite(1), wider.terms.open);
        for (0..64) |_| try wider.finish();
        try wider.begin();
        try deep(finite(0), wider.terms.open);
        try wider.finish();
    }
}
