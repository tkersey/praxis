const std = @import("std");
const factor = @import("praxis").factor;
const oracle = @import("oracle");
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

const all = std.math.maxInt(u64);
const histories = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7 };
const together = [_]u64{ 0, 3, 4, 7 };

fn bit(i: usize) u64 {
    std.debug.assert(i < 64);
    return @as(u64, 1) << @intCast(i);
}

fn questions(comptime n: usize, radix: u64, id: usize) [n]u64 {
    var result: [n]u64 = undefined;
    var word: u64 = id;
    for (&result) |*demand| {
        demand.* = word % radix;
        word /= radix;
    }
    std.debug.assert(word == 0);
    return result;
}

fn direct(history: u64, demands: []const u64) u64 {
    var vector: u64 = 0;
    next: for (demands, 0..) |demand, y| {
        var missing = demand;
        while (missing != 0) {
            const atom = bit(@ctz(missing));
            if (history & atom == 0) continue :next;
            missing -= atom;
        }
        vector |= bit(y);
    }
    return vector;
}

fn image(source: [3]u64, target: [2]u64, domain: []const u64) ?[8]?u64 {
    var map: [8]?u64 = @splat(null);
    for (domain) |history| {
        const x: usize = @intCast(direct(history, &source));
        const y = direct(history, &target);
        if (map[x]) |prev| {
            if (prev != y) return null;
        }
        map[x] = y;
    }
    return map;
}

fn witness(
    source: []const u64,
    target: []const u64,
    domain: []const u64,
    pair: factor.Separation,
) !void {
    try expect(std.mem.findScalar(u64, domain, pair.left) != null);
    try expect(std.mem.findScalar(u64, domain, pair.right) != null);
    try equal(direct(pair.left, source), direct(pair.right, source));
    try expect(pair.question < target.len);
    const difference = direct(pair.left, target) ^ direct(pair.right, target);
    try expect(difference & bit(pair.question) != 0);
}

test "A1 all three-atom ports factor exactly or separate two histories" {
    var decodable: usize = 0;
    var impossible: usize = 0;
    for (0..512) |i| {
        const source = questions(3, 8, i);
        for (0..64) |j| {
            const target = questions(2, 8, j);
            const solution = try factor.lift(&source, &target);
            if (image(source, target, &histories)) |_| {
                try expect(solution == .exact);
                for (target, solution.exact.groups()) |demand, group| {
                    try equal(direct(demand, &source), group);
                }
                for (histories) |history| {
                    const input = direct(history, &source);
                    const actual = try solution.exact.decode(input, all);
                    try equal(direct(history, &target), actual);
                }
                decodable += 1;
            } else {
                try expect(solution == .impossible);
                try witness(&source, &target, &histories, solution.impossible);
                impossible += 1;
            }
        }
    }
    try equal(8291, decodable);
    try equal(24477, impossible);
}

fn unchecked(
    source: []const u64,
    demand: u64,
    history: u64,
    order: enum { correct, reversed },
) u64 {
    var row: u64 = 0;
    for (source, 0..) |question, i| {
        const included = switch (order) {
            .correct => direct(demand, &.{question}),
            .reversed => direct(question, &.{demand}),
        };
        if (included == 1) row |= bit(i);
    }
    return direct(direct(history, source), &.{row});
}

test "A1 an empty conjunction is legal only for covered demands" {
    const empty = (try factor.lift(&.{}, &.{0})).exact;
    try equal(1, try empty.decode(0, 0));
    try expect(unchecked(&.{}, 1, 0, .correct) != direct(0, &.{1}));
    const gap = (try factor.lift(&.{}, &.{1})).impossible;
    try witness(&.{}, &.{1}, &histories, gap);
    const source = [_]u64{ 1, 3 };
    const correct = (try factor.lift(&source, &.{1})).exact;
    try equal(1, try correct.decode(direct(1, &source), all));
    try expect(unchecked(&source, 1, 1, .reversed) != direct(1, &.{1}));
    const wrong_way = (try factor.lift(&.{3}, &.{1})).impossible;
    try witness(&.{3}, &.{1}, &histories, wrong_way);
}

test "A1 default rows can only answer empty demands" {
    const identity = (try factor.lift(&.{1}, &.{1})).exact;
    const missing = factor.Lift{ .source = identity.source, .target = identity.target };
    try expectError(error.InvalidCover, missing.decode(0, 0));
    try expectError(error.MissingSupport, identity.decode(0, 0));
    const empty = (try factor.lift(&.{0}, &.{0})).exact;
    const constant = factor.Lift{ .source = empty.source, .target = empty.target };
    try equal(1, try constant.decode(0, 0));
    try expectError(error.MissingSupport, empty.decode(0, 0));
}

test "A1 public rows must agree with direct answers before decoding, narrowing or composition" {
    for (0..16) |i| {
        const source = questions(2, 4, i);
        const before = (try factor.lift(&source, &source)).exact;
        for ([_]u64{ 1, 2, 3, 0 }) |demand| {
            const target = [_]u64{demand};
            const discard = (try factor.lift(&target, &.{})).exact;
            var route = factor.Lift{ .source = before.source, .target = discard.source };
            for (0..8) |row| {
                route.rows[0] = row;
                const exact = for (0..4) |history| {
                    const observed = direct(history, &source);
                    if (direct(observed, &.{row}) != direct(history, &target)) break false;
                } else true;
                if (exact) {
                    for (0..4) |history| {
                        const observed = direct(history, &source);
                        try equal(direct(history, &target), try route.decode(observed, row));
                    }
                    if (row != 0) try expectError(error.MissingSupport, route.decode(0, 0));
                    continue;
                }
                try expectError(error.InvalidCover, route.decode(0, 0));
                try expectError(error.InvalidCover, route.select(&.{row & 3}));
                try expectError(error.InvalidCover, before.then(&route));
                try expectError(error.InvalidCover, route.then(&discard));
            }
        }
    }
}

test "A1 every public row and both port lengths must fit their domains" {
    const identity = (try factor.lift(&.{ 1, 2 }, &.{ 1, 2 })).exact;
    var invalid = identity;
    invalid.rows[1] |= bit(63);
    try expectError(error.InvalidCover, invalid.decode(3, all));
    try expectError(error.InvalidCover, invalid.select(identity.groups()));
    invalid = identity;
    invalid.source.len = 65;
    try expectError(error.TooManyQuestions, invalid.decode(0, 0));
    try expectError(error.TooManyQuestions, identity.then(&invalid));
    invalid = identity;
    invalid.target.len = 65;
    try expectError(error.TooManyQuestions, invalid.decode(0, 0));
    try expectError(error.TooManyQuestions, invalid.then(&identity));
    try expectError(error.TooManyQuestions, invalid.select(&.{}));
}

test "A2 comparison over all ports when a and b always co-occur" {
    var decodable: usize = 0;
    var impossible: usize = 0;
    for (0..512) |i| {
        const source = questions(3, 8, i);
        for (0..64) |j| {
            const target = questions(2, 8, j);
            const domain = factor.Inventory{ .complete = &together };
            const solution = try factor.Restricted(4).derive(&source, &target, domain);
            if (image(source, target, &together)) |map| {
                try expect(solution == .exact);
                for (map, 0..) |output, input| {
                    const actual = solution.exact.decode(input);
                    if (output) |y| {
                        try equal(y, try actual);
                    } else {
                        try expectError(error.UnreachableInput, actual);
                    }
                }
                decodable += 1;
            } else {
                try expect(solution == .impossible);
                try witness(&source, &target, &together, solution.impossible);
                impossible += 1;
            }
        }
    }
    try equal(20891, decodable);
    try equal(11877, impossible);
}

test "A2 missing information and exhaustion are distinct from impossibility" {
    const complete = factor.Inventory{ .complete = &.{ 7, 4, 3, 0, 7 } };
    const actual = (try factor.Restricted(2).derive(&.{1}, &.{2}, complete)).exact;
    try equal(2, actual.count);
    try equal(0, try actual.decode(0));
    try equal(1, try actual.decode(1));
    try expectError(error.UnreachableInput, actual.decode(2));
    try expect((try factor.lift(&.{1}, &.{2})) == .impossible);
    try expect((try factor.Restricted(2).derive(&.{1}, &.{2}, .unknown)) == .unknown);
    try expect((try factor.Restricted(1).derive(&.{1}, &.{2}, complete)) == .exhausted);
    try expect((try factor.Restricted(0).derive(&.{}, &.{}, complete)) == .exhausted);
    const empty = factor.Inventory{ .complete = &.{} };
    try expectError(error.EmptyDomain, factor.Restricted(1).derive(&.{}, &.{}, empty));
}

test "A3 each covered chain preserves all answers despite different supports" {
    var chains: usize = 0;
    var different: usize = 0;
    for (0..64) |i| {
        const j = questions(3, 4, i);
        for (0..16) |m| {
            const k = questions(2, 4, m);
            const first = try factor.lift(&j, &k);
            if (first != .exact) continue;
            for (0..16) |n| {
                const l = questions(2, 4, n);
                const second = try factor.lift(&k, &l);
                if (second != .exact) continue;
                const composed = try first.exact.then(&second.exact);
                const largest = (try factor.lift(&j, &l)).exact;
                chains += 1;
                if (!std.mem.eql(u64, composed.groups(), largest.groups())) different += 1;
                for (0..4) |history| {
                    const x = direct(history, &j);
                    const y = try first.exact.decode(x, all);
                    const z = direct(history, &l);
                    try equal(z, try second.exact.decode(y, all));
                    try equal(z, try composed.decode(x, composed.support()));
                    try equal(z, try largest.decode(x, largest.support()));
                }
            }
        }
    }
    try equal(3196, chains);
    try equal(588, different);
}

test "A3 chosen covers keep their own duties after support withdrawal" {
    const source = [_]u64{ 1, 2, 3 };
    const largest = (try factor.lift(&source, &.{3})).exact;
    const first = (try factor.lift(&source, &.{ 1, 2 })).exact;
    const second = (try factor.lift(&.{ 1, 2 }, &.{3})).exact;
    const swapped = (try factor.lift(&.{ 2, 1 }, &.{3})).exact;
    try expectError(error.IncompatiblePorts, first.then(&swapped));
    const staged = try first.then(&second);
    const cheapest = try largest.select(&.{4});
    try equal(7, largest.support());
    try equal(3, staged.support());
    try equal(4, cheapest.support());
    try expectError(error.InvalidCover, largest.select(&.{}));
    try expectError(error.InvalidCover, largest.select(&.{2}));
    try expectError(error.InvalidCover, largest.select(&.{12}));
    try expectError(error.MissingSupport, largest.decode(7, 3));
    try expectError(error.MissingSupport, staged.decode(7, 5));
    try expectError(error.MissingSupport, cheapest.decode(7, 3));
    try expectError(error.UnreachableInput, largest.decode(3, 7));
    try expectError(error.UnreachableInput, largest.decode(15, 7));
    for (0..4) |history| {
        const x = direct(history, &source);
        const y = direct(history, &.{3});
        try equal(y, try staged.decode(x & 3, 3));
        try equal(y, try cheapest.decode(x & 4, 4));
    }
}

const constants = [_]u64{ 5, 10 };
const policies = [_]u64{ 5, 9, 6, 10 };

test "A4 closed migration refuses each of the 21 indistinguishable pairs" {
    const unrestricted = try factor.lift(&constants, &policies);
    try expect(unrestricted == .impossible);
    var refused: usize = 0;
    for (0..16) |a| {
        const newer = oracle.menu(0, @intCast(a));
        try equal(newer, try factor.answers(a, &policies));
        const old = try factor.answers(a, &constants);
        try equal((newer & 1) | ((newer & 8) >> 2), old);
        for (a + 1..16) |b| {
            const other = oracle.menu(0, @intCast(b));
            const pair = [_]u64{ a, b };
            const result = try factor.Restricted(2).derive(
                &constants,
                &policies,
                .{ .complete = &pair },
            );
            if ((newer & 9) == (other & 9) and newer != other) {
                try expect(result == .impossible);
                try witness(&constants, &policies, &pair, result.impossible);
                refused += 1;
            } else {
                try expect(result == .exact);
                try equal(newer, try result.exact.decode(old));
                try equal(other, try result.exact.decode(try factor.answers(b, &constants)));
            }
        }
    }
    try equal(21, refused);
}

const Owner = struct {
    const Subject = enum { first, second, third };
    const Receipt = struct { subject: Subject, old: u64 };
    const extra = [_]u64{ 9, 6 };
    const extended = constants ++ extra;

    records: [3]u64,
    permit: ?Subject = null,
    reads: usize = 0,

    fn migrate(self: *Owner, receipt: Receipt) !u64 {
        const route = (try factor.lift(&extended, &policies)).exact;
        if (self.permit != receipt.subject) return error.MissingSupport;
        self.reads += 1;
        const history = self.records[@backingInt(receipt.subject)];
        if (try factor.answers(history, &constants) != receipt.old) return error.StaleInput;
        const supplement = try factor.answers(history, &extra);
        return route.decode(receipt.old | (supplement << constants.len), 0b1111);
    }
};

test "A4 only a currently authorized owner can add the missing distinction" {
    var owner = Owner{ .records = .{ 5, 7, 13 } };
    const subjects = [_]Owner.Subject{ .first, .second, .third };
    for (subjects, [_]u64{ 1, 5, 3 }, 0..) |subject, menu, i| {
        const old = try factor.answers(owner.records[i], &constants);
        try equal(1, old);
        const receipt = Owner.Receipt{ .subject = subject, .old = old };
        try expectError(error.MissingSupport, owner.migrate(receipt));
        owner.permit = subjects[(i + 1) % subjects.len];
        try expectError(error.MissingSupport, owner.migrate(receipt));
        owner.permit = subject;
        const recorded = try owner.migrate(receipt);
        owner.permit = null;
        try expectError(error.MissingSupport, owner.migrate(receipt));
        try equal(i + 1, owner.reads);
        try equal(menu, recorded);
    }
    owner.permit = .first;
    try expectError(error.StaleInput, owner.migrate(.{ .subject = .first, .old = 0 }));
}

fn joinMarginals(goal: u64) u64 {
    var joined: u64 = 0;
    triple: for (0..8) |assignment| {
        for ([_]usize{ 0b011, 0b101, 0b110 }) |keep| {
            for (0..8) |candidate| {
                if (goal & bit(candidate) == 0) continue;
                if ((assignment & keep) == (candidate & keep)) break;
            } else continue :triple;
        }
        joined |= bit(assignment);
    }
    return joined;
}

fn compileMenus(goal: u64) !factor.Menus(2) {
    return factor.Menus(2).compile(.{ goal & 15, goal >> 4 }, &policies);
}

test "A5 compile exactly the distinct menus on all 256 goals" {
    var merged: usize = 0;
    var separate: usize = 0;
    var enlarged: usize = 0;
    var full: usize = 0;
    for (0..256) |goal| {
        const result = try compileMenus(goal);
        const left = oracle.menu(0, @intCast(goal & 15));
        const right = oracle.menu(0, @intCast(goal >> 4));
        try equal(left, result.rows[result.row_of[0]]);
        try equal(right, result.rows[result.row_of[1]]);
        try equal(left & right, result.uniform());
        if (left == right) {
            try equal(1, result.count);
            try equal(result.row_of[0], result.row_of[1]);
            merged += 1;
        } else {
            try equal(2, result.count);
            try expect(result.row_of[0] != result.row_of[1]);
            separate += 1;
        }
        const joined = joinMarginals(goal);
        try equal(goal, joined & goal);
        if (goal != joined) enlarged += 1;
        if (joined == 255) full += 1;
    }
    try equal(58, merged);
    try equal(198, separate);
    try equal(90, enlarged);
    try equal(35, full);
}

test "A5 even parity and unconstrained goals have identical full marginals" {
    const parity = try compileMenus(0b01101001);
    try equal(2, parity.rows[parity.row_of[0]]);
    try equal(4, parity.rows[parity.row_of[1]]);
    try equal(0, parity.uniform());
    const widened = joinMarginals(0b01101001);
    try equal(255, widened);
    const any = try compileMenus(widened);
    try equal(1, any.count);
    try equal(15, any.uniform());
}

test "all 64 atoms and questions are usable and compiled routes own their demands" {
    var source: [64]u64 = undefined;
    for (&source, 0..) |*demand, i| demand.* = bit(i);
    var target = source;
    const route = (try factor.lift(&source, &target)).exact;
    source[63] = 0;
    target[0] = bit(63);
    try equal(bit(63), try route.decode(bit(63), all));
    try equal(all, try route.decode(all, all));
    try equal(all, route.support());
    try expectError(error.MissingSupport, route.decode(all, all ^ bit(63)));
    const too_many: [65]u64 = @splat(0);
    try expectError(error.TooManyQuestions, factor.answers(0, &too_many));
    try expectError(error.TooManyQuestions, factor.lift(&too_many, &.{}));
    try expectError(error.TooManyQuestions, factor.lift(&.{}, &too_many));
    try expectError(error.TooManyQuestions, factor.Restricted(1).derive(&.{}, &too_many, .unknown));
    try expectError(error.TooManyQuestions, factor.Menus(1).compile(.{0}, &too_many));
    try expectError(error.EmptyDomain, factor.Menus(0).compile(.{}, &.{}));
}

test "A2 restricted tables retain the first witness and respect inventory order at capacity" {
    const R = factor.Restricted(4);
    const source = [_]u64{ 1, 2 };
    const target = [_]u64{ 4, 8 };
    const inputs = [_]u64{ 3, 1, 2, 0, 19, 15 };
    const conflict = (try R.derive(&source, &target, .{ .complete = &inputs })).impossible;
    try equal(3, conflict.left);
    try equal(15, conflict.right);
    try equal(0, conflict.question);
    const table = (try R.derive(&source, &target, .{ .complete = inputs[0..5] })).exact;
    for (0..4) |i| {
        try equal(i, table.entries[i].input);
        try equal(0, try table.decode(i));
    }
    const overflow = try factor.Restricted(3).derive(&source, &target, .{ .complete = &inputs });
    try expect(overflow == .exhausted);
}

test "A2 restricted inputs sharing 63 low bits stay distinct" {
    var singletons: [64]u64 = undefined;
    for (&singletons, 0..) |*q, i| q.* = bit(i);
    var uses: [65]u64 = undefined;
    for (0..64) |i| uses[i] = bit(i);
    uses[64] = 0;
    const table = (try factor.Restricted(65).derive(
        &singletons,
        &.{bit(63)},
        .{ .complete = &uses },
    )).exact;
    for (uses) |history| try equal(history >> 63, try table.decode(history));
    try expectError(error.UnreachableInput, table.decode(3));
}

test "A2 large restricted tables and menus outlive their shared scratch" {
    const n = 1 << 17;
    const R = factor.Restricted(n);
    const M = factor.Menus(n);
    const Buffer = struct {
        var inputs: [n]u64 = undefined;
        var links: R.Scratch = undefined;
        var table: R.Table = undefined;
        var menus: M = undefined;
    };
    var singletons: [17]u64 = undefined;
    for (&singletons, 0..) |*q, i| q.* = bit(i);
    for (&Buffer.inputs, 0..) |*h, i| h.* = n - 1 - i;
    const result = try R.deriveInto(
        &singletons,
        &.{8},
        .{ .complete = &Buffer.inputs },
        &Buffer.table,
        &Buffer.links,
    );
    try Buffer.menus.compileInto(&Buffer.inputs, &singletons, &Buffer.links);
    @memset(&Buffer.links, .{ 0, 0 });
    try equal(n, result.exact.count);
    try equal(n, Buffer.menus.count);
    for (&Buffer.inputs, 0..) |history, i| {
        try equal((history >> 3) & 1, try result.exact.decode(history));
        try equal(i, Buffer.menus.row_of[i]);
        try equal(history, Buffer.menus.rows[i]);
    }
    try equal(0, Buffer.menus.uniform());
}

test "A2 failed requests preserve the table and nonexact outcomes expose no partial rows" {
    const R = factor.Restricted(2);
    var table: R.Table = undefined;
    var scratch: R.Scratch = undefined;
    const full = factor.Inventory{ .complete = &.{ 1, 2, 3 } };
    const result = try R.deriveInto(&.{1}, &.{1}, full, &table, &scratch);
    const too_many: [65]u64 = @splat(0);
    try expectError(
        error.TooManyQuestions,
        R.deriveInto(&too_many, &.{}, .unknown, &table, &scratch),
    );
    try expectError(
        error.EmptyDomain,
        R.deriveInto(&.{}, &.{}, .{ .complete = &.{} }, &table, &scratch),
    );
    try equal(1, try result.exact.decode(1));
    const conflict = (try R.deriveInto(&.{1}, &.{2}, full, &table, &scratch)).impossible;
    try equal(1, conflict.left);
    try equal(3, conflict.right);
    try expectError(error.UnreachableInput, table.decode(1));
    try expect((try R.deriveInto(&.{ 1, 2 }, &.{1}, full, &table, &scratch)) == .exhausted);
    try equal(0, table.count);
    _ = try R.deriveInto(&.{1}, &.{1}, full, &table, &scratch);
    try expect((try R.deriveInto(&.{}, &.{}, .unknown, &table, &scratch)) == .unknown);
    try equal(0, table.count);
}

test "A5 menus preserve first discovery through the last bit and repeated rows" {
    var singletons: [64]u64 = undefined;
    for (&singletons, 0..) |*q, i| q.* = bit(i);
    const inputs = singletons ++ [_]u64{ 0, 0, bit(63) };
    const menus = try factor.Menus(inputs.len).compile(inputs, &singletons);
    try equal(65, menus.count);
    for (inputs[0..65], 0..) |history, i| {
        try equal(history, menus.rows[i]);
        try equal(i, menus.row_of[i]);
    }
    try equal(64, menus.row_of[65]);
    try equal(63, menus.row_of[66]);
}

test "A2 callers can decode an exact result even when a specialization exhausts" {
    const Caller = struct {
        fn read(comptime n: u32) factor.Error!?u64 {
            const R = factor.Restricted(n);
            const result = try R.derive(&.{1}, &.{1}, .{ .complete = &.{1} });
            return switch (result) {
                .exact => |table| try table.decode(1),
                .exhausted => null,
                else => unreachable,
            };
        }
    };
    try equal(null, try Caller.read(0));
    try equal(1, try Caller.read(1));
    const table = factor.Restricted(0).Table{};
    try expectError(error.UnreachableInput, table.decode(0));
}

test "A5 a uniform query propagates an empty domain through the same caller" {
    const Caller = struct {
        fn read(comptime n: u32, inputs: [n]u64) factor.Error!u64 {
            return (try factor.Menus(n).compile(inputs, &.{ 1, 2 })).uniform();
        }
    };
    try expectError(error.EmptyDomain, Caller.read(0, .{}));
    try equal(1, try Caller.read(2, .{ 1, 3 }));
}
