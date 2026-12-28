const std = @import("std");
const Run = @import("detached.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualDeep;
const Text = []const u8;
const Profile = enum(usize) { inspect = 0, activate = 10, remove = 14, amend = 18 };

fn bit(n: usize) usize {
    return @as(usize, 1) << @intCast(n);
}

fn apply(f: usize, r: usize) usize {
    return @intFromBool(f & bit(1 - r) != 0);
}

const Body = enum {
    xor,
    nested,
    mixed,

    fn code(body: Body) Text {
        return switch (body) {
            .xor => "14157",
            .nested => "154",
            .mixed => "146158342579",
        };
    }

    fn answer(body: Body, x: usize, y: usize, r: usize) usize {
        return switch (body) {
            .xor => apply(x ^ y, r),
            .nested => apply(x, apply(y, r)),
            .mixed => ((1 ^ apply(x, r)) & apply(y, r)) | (apply(x, 1) ^ apply(y, 0)),
        };
    }

    fn demand(body: Body, x: usize, y: usize) usize {
        return bit(body.answer(x, y, 0)) | bit(2 + body.answer(x, y, 1));
    }

    fn menu(body: Body, entry: usize) usize {
        var result: usize = 0;
        for (0..4) |y| {
            const need = body.demand(entry / 16, y);
            if (entry & need == need) result |= bit(y);
        }
        return result;
    }
};

const Query = struct { profile: Profile, visible: usize = 3, body: Body = .xor };

const History = struct {
    entry: usize,
    y: ?usize = null,
    r: ?usize = null,

    fn phase(h: History) usize {
        return if (h.y == null) 0 else if (h.r == null) 1 else 2;
    }

    fn view(h: History, body: Body) usize {
        return if (h.y == null) body.menu(h.entry) else 15 + h.phase();
    }

    fn key(h: History) usize {
        return h.entry * 13 + if (h.y) |y| (if (h.r) |r| 5 + y * 2 + r else 1 + y) else 0;
    }

    fn step(h: *History, action: usize, q: Query) usize {
        if (action < 4) {
            if (h.y) |y| return if (action == y) 1 else 3;
            if (q.body.menu(h.entry) & bit(action) == 0) return 2;
            h.y = action;
            return 1;
        }
        if (action < 6) {
            const y = h.y orelse return 4;
            const r = action - 4;
            if (h.r != null and h.r != r) return 3;
            h.r = r;
            const value = if (q.visible & bit(r) == 0) 2 else q.body.answer(h.entry / 16, y, r);
            return 6 + 3 * r + value;
        }
        if (action < 10 or h.y != null) return 4;
        const atom = bit((action - 10) % 4);
        h.entry = if (action < 14) h.entry & ~atom else h.entry | atom;
        return 5;
    }
};

const Edge = struct { output: usize, target: usize };
const Row = struct { class: usize, sort: usize, view: usize, edges: []const Edge };
const Table = struct { actions: usize, states: usize, entries: [64]usize, rows: []const Row };

const Simulation = struct {
    const State = struct { h: History, id: usize, edges: [18]Edge = undefined };
    states: [256]State = undefined,
    count: usize = 0,
    indices: [64 * 13]?usize = @splat(null),
    changed: usize = 0,

    fn enter(s: *Simulation, h: History, id: usize) !usize {
        if (s.indices[h.key()]) |i| {
            try equal(s.states[i].id, id);
            return i;
        }
        const index = s.count;
        try expect(index < s.states.len);
        s.states[index] = .{ .h = h, .id = id };
        s.indices[h.key()] = index;
        s.count += 1;
        return index;
    }

    fn check(s: *Simulation, table: Table, q: Query, fixed: bool) !void {
        try equal(@backingInt(q.profile), table.actions);
        try equal(table.rows.len, table.states);
        try expect(table.states <= s.states.len);
        for (table.entries, 0..) |id, i| _ = try s.enter(.{ .entry = i }, id);
        var seen: [256]bool = @splat(false);
        var i: usize = 0;
        while (i < s.count) : (i += 1) {
            const state = &s.states[i];
            try expect(state.id < table.states);
            seen[state.id] = true;
            const row = table.rows[state.id];
            try equal(state.id, row.class);
            try equal(state.h.phase(), row.sort);
            try equal(state.h.view(q.body), row.view);
            try equal(table.actions, row.edges.len);
            for (row.edges, 0..) |edge, a| {
                var next = state.h;
                const output = next.step(a, q);
                if (fixed) {
                    var prior = state.h;
                    const original = prior.step(a, .{ .profile = q.profile, .body = q.body });
                    try equal(original, edge.output);
                    if (output != edge.output) s.changed += 1;
                } else try equal(output, edge.output);
                state.edges[a] = .{ .output = output, .target = try s.enter(next, edge.target) };
            }
        }
        try equal(@as(usize, if (table.actions == 0) 64 else 256), s.count);
        try expect(std.mem.allEqual(bool, seen[0..table.states], true));
    }

    fn minimum(s: *const Simulation, table: Table, body: Body) !usize {
        const states = s.states[0..s.count];
        var mark: [256][256]?u8 = @splat(@splat(null));
        var changed = true;
        while (changed) {
            changed = false;
            for (states, 0..) |*x, i| for (states[0..i], 0..) |*y, j| {
                if (mark[i][j] != null) continue;
                const immediate = x.h.phase() != y.h.phase() or x.h.view(body) != y.h.view(body);
                const action: u8 = if (immediate) 18 else for (0..table.actions) |a| {
                    const l = x.edges[a];
                    const r = y.edges[a];
                    if (l.output != r.output or mark[l.target][r.target] != null) break @intCast(a);
                } else continue;
                mark[i][j] = action;
                mark[j][i] = action;
                changed = true;
            };
        }

        for (states, 0..) |*x, i| for (states[0..i], 0..) |*y, j| {
            var a = x.id;
            var b = y.id;
            if (mark[i][j] == null) {
                if (a != b) return error.RedundantRows;
                continue;
            }
            try expect(a != b);
            var l = i;
            var r = j;
            for (0..s.count * (s.count - 1) / 2) |_| {
                const action = mark[l][r] orelse return error.MissingWitness;
                const left = table.rows[a];
                const right = table.rows[b];
                if (action == 18) {
                    try expect(left.sort != right.sort or left.view != right.view);
                    break;
                }
                if (left.edges[action].output != right.edges[action].output) break;
                a = left.edges[action].target;
                b = right.edges[action].target;
                l = states[l].edges[action].target;
                r = states[r].edges[action].target;
            } else return error.CyclicWitness;
        };
        return table.states * (table.states - 1) / 2;
    }
};

const Race = struct {
    entry: usize,
    y: usize,
    edit: usize,
    activation: usize,
    receipts: [2]?usize,
};

const Migration = struct { constants: usize, menu: usize };

fn checkMigrations(records: []const Migration, body: Body) !void {
    try equal(16, records.len);
    var conflicts: usize = 0;
    for (records, 0..) |record, mask| {
        const choices = body.menu(mask);
        try equal(Migration{ .constants = choices & 9, .menu = choices }, record);
        if (body == .xor) {
            const zeros: usize = @intFromBool(mask & 5 == 5);
            try equal(zeros + 8 * @as(usize, @intFromBool(mask & 10 == 10)), record.constants);
            for (records[0..mask]) |prior| {
                if (prior.constants == record.constants and prior.menu != record.menu)
                    conflicts += 1;
            }
        }
    }
    if (body == .xor) {
        try equal(21, conflicts);
        try equal([_]usize{ 1, 5, 3 }, .{ records[5].menu, records[7].menu, records[13].menu });
    }
}

fn races(trials: []const Race, q: Query) !void {
    try equal(512, trials.len);
    var counts: [3]usize = @splat(0);
    var i: usize = 0;
    for (0..64) |entry| for (0..4) |y| {
        if (q.body.menu(entry) & bit(y) == 0) continue;
        for (0..8) |edit| {
            var h = History{ .entry = entry };
            _ = h.step(10 + edit, q);
            const activation = h.step(y, q);
            var receipts: [2]?usize = @splat(null);
            if (activation == 1) for (&receipts, 4..) |*out, a| {
                var branch = h;
                out.* = branch.step(a, q);
            };
            try equal(Race{
                .entry = entry,
                .y = y,
                .edit = edit,
                .activation = activation,
                .receipts = receipts,
            }, trials[i]);
            counts[if (activation == 2) 0 else if (h.entry != entry) 1 else 2] += 1;
            i += 1;
        }
    };
    try equal([_]usize{ 128, 128, 256 }, counts);
}

const Status = enum { committed, replayed, rejected };
const Observation = struct {
    start: usize,
    result: struct { status: Status, output: usize },
    revision: usize,
    target: usize,
};
const Owner = struct { entry: u6, y: ?u2, r: ?u1, edges: []const Observation };
const Report = struct { trials: []const Race, migrations: []const Migration, rows: []const Owner };
const Counts = struct {
    committed: usize = 0,
    replayed: usize = 0,
    rejected: usize = 0,
    idempotent: usize = 0,
};

fn owners(s: *const Simulation, table: Table, rows: []const Owner) !void {
    var counts: Counts = .{};
    try equal(s.count, rows.len);
    var seen: [256]bool = @splat(false);
    for (rows) |row| {
        const h = History{
            .entry = row.entry,
            .y = if (row.y) |y| y else null,
            .r = if (row.r) |v| v else null,
        };
        const index = s.indices[h.key()] orelse return error.UnknownHistory;
        const state = &s.states[index];
        try expect(!seen[index]);
        seen[index] = true;
        try equal(state.h, h);
        try equal(table.actions, row.edges.len);
        for (row.edges, 0..) |edge, a| {
            const transition = state.edges[a];
            const next = &s.states[transition.target];
            const edit = a >= 10 and h.y == null;
            const retry = h.y == a or (h.r != null and a == 4 + h.r.?);
            const commit = edit or next.h.phase() > h.phase();
            const status: Status = if (commit) .committed else if (retry) .replayed else .rejected;
            try equal(Observation{
                .start = state.id,
                .result = .{ .status = status, .output = transition.output },
                .revision = h.phase() + @intFromBool(commit),
                .target = next.id,
            }, edge);
            switch (status) {
                .committed => counts.committed += 1,
                .replayed => counts.replayed += 1,
                .rejected => counts.rejected += 1,
            }
            if (edit and next.h.entry == h.entry) counts.idempotent += 1;
        }
    }
    const edits = 64 * (table.actions - 10);
    try equal(Counts{
        .committed = 192 + edits,
        .replayed = 320,
        .rejected = 2048 + 3 * edits,
        .idempotent = edits / 2,
    }, counts);
}

const Sha256 = std.crypto.hash.sha2.Sha256;

fn source(alloc: std.mem.Allocator, q: Query) !Text {
    const code = q.body.code();
    const bytes = try alloc.alloc(u8, 63 + 2 * code.len);
    @memcpy(bytes[0..8], "PRAX\x01\x00\x01\x00");
    std.mem.writeInt(u64, bytes[8..16], bytes.len - 48, .little);
    @memcpy(bytes[48..54], "\x01\x00\x01\x00\x04\x00");
    bytes[54] = @intCast(q.visible);
    std.mem.writeInt(u64, bytes[55..63], code.len, .little);
    for (code, 0..) |op, i| std.mem.writeInt(u16, bytes[63 + 2 * i ..][0..2], op - '0', .little);
    var hash = Sha256.init(.{});
    hash.update(bytes[0..16]);
    hash.update(bytes[48..]);
    hash.final(bytes[16..48]);
    return bytes;
}

fn checkOffer(issued: Text, q: Query) !Text {
    if (issued.len <= 32 + 128) return error.ShortOffer;
    const bytes = issued[32..];
    const tag: u8 = switch (q.profile) {
        .inspect => 1,
        .activate => 2,
        .remove => 3,
        .amend => 4,
    };
    const code = q.body.code();
    var hash = Sha256.init(.{});
    hash.update("Praxis/Boolean/1");
    hash.update(&.{ tag, @intCast(q.visible), @intCast(code.len) });
    for (code) |op| hash.update(&.{op - '0'});
    if (!std.mem.eql(u8, &hash.finalResult(), bytes[0..32])) return error.WrongBinding;
    for (0..16) |i| {
        const need = q.body.demand(i / 4, i % 4);
        if (issued[i] != need) return error.WrongDemand;
        if (issued[16 + i] != need) return error.WrongCover;
    }
    return bytes;
}

fn fixture(r: *const Run) !void {
    const Record = struct { profile: Text, visible: usize, source: Text };
    const json = try std.Io.Dir.cwd().readFileAlloc(r.io, r.args[4], r.arena, .limited(4096));
    const record = try r.parse(Record, json);
    if (!std.mem.eql(u8, record.profile, "amend") or record.visible != 3)
        return error.WrongSourceExample;
    const buffer = try r.arena.alloc(u8, record.source.len / 2);
    const input = try std.fmt.hexToBytes(buffer, record.source);
    try expect(input.len != 0);
    try equal(try source(r.arena, .{ .profile = .amend }), input);
    const argv = [_]Text{ r.args[0], "--source" };
    const imported = try r.run(&argv, input);
    const visible = try std.fmt.allocPrint(r.arena, "{d}", .{record.visible});
    const typed = try r.run(&.{ r.args[0], record.profile, visible }, "");
    try equal(typed, imported);
    try r.reject(&argv, input[0 .. input.len - 1], "Malformed");
}

const Trial = struct { trusted: Text, input: Text, table: Table, issued: Text, pairs: usize };

fn derive(r: *const Run, q: Query) !Trial {
    const issued = if (q.body == .xor)
        try r.run(&.{
            r.args[0],
            @tagName(q.profile),
            try std.fmt.allocPrint(r.arena, "{d}", .{q.visible}),
        }, "")
    else
        try r.run(&.{ r.args[0], "--source" }, try source(r.arena, q));
    const bytes = try checkOffer(issued, q);
    const trusted = try r.hex(bytes[0..128]);
    const input = bytes[128..];
    const table = try r.parse(Table, try r.run(&.{ r.args[2], trusted }, input));
    var sim: Simulation = .{};
    try sim.check(table, q, false);
    if (q.profile != .inspect) {
        const report = try r.parse(Report, try r.run(&.{ r.args[3], trusted }, input));
        try owners(&sim, table, report.rows);
        if (q.profile == .amend) {
            try checkMigrations(report.migrations, q.body);
            try races(report.trials, q);
        }
    }
    return .{
        .trusted = trusted,
        .input = input,
        .table = table,
        .issued = issued,
        .pairs = try sim.minimum(table, q.body),
    };
}

fn crossed(r: *const Run, left: Trial, right: Trial) !void {
    try r.reject(&.{ r.args[2], left.trusted }, right.input, "WrongPlan");
    try r.reject(&.{ r.args[2], right.trusted }, left.input, "WrongPlan");
}

fn conventional(r: *const Run, q: Query) !Table {
    const args = [_]Text{ r.args[1], @tagName(q.profile), q.body.code() };
    const argc = if (q.body == .xor) @as(usize, 2) else 3;
    const full = try r.parse(Table, try r.run(args[0..argc], ""));
    try equal(@as(usize, if (q.profile == .inspect) 64 else 256), full.states);
    var sim: Simulation = .{};
    try sim.check(full, q, false);
    return full;
}

fn changedPromise(fixed: Table, q: Query) !void {
    var sim: Simulation = .{};
    try sim.check(fixed, q, true);
    try equal(128, sim.changed);
}

fn authoredBodies(r: *const Run) !void {
    try equal(5, Body.nested.menu(16 + 7));
    try equal(1, Body.nested.menu(16 + 5));
    try equal(10, Body.xor.menu(16 + 7));
    try equal(2, Body.xor.menu(16 + 5));
    var previous: [2]Trial = undefined;
    for ([_]Body{ .nested, .mixed }) |body| {
        const full = try conventional(r, .{ .profile = .amend, .body = body });
        try changedPromise(full, .{ .profile = .amend, .body = body, .visible = 1 });
        for ([_]usize{ 3, 1 }, 0..) |visible, i| {
            const trial = try derive(r, .{ .profile = .amend, .body = body, .visible = visible });
            if (body == .mixed) try crossed(r, previous[i], trial);
            previous[i] = trial;
        }
    }
}

pub fn compare(r: *Run) ![]const u8 {
    try equal(5, r.args.len);
    try fixture(r);
    for (1..3) |visible| _ = try derive(r, .{ .profile = .amend, .visible = visible });
    var pairs: usize = 0;
    const profiles = [_]Profile{ .inspect, .activate, .remove, .amend };
    for (profiles, [_]usize{ 10, 69, 69, 96 }) |profile, states| {
        const q = Query{ .profile = profile };
        const full = try conventional(r, q);
        const trial = try derive(r, q);
        try equal(states, trial.table.states);
        pairs += trial.pairs;
        if (profile == .activate) {
            const missing = try r.arena.dupe(u8, trial.issued);
            missing[16] &= ~@as(u8, 1);
            try std.testing.expectError(error.WrongCover, checkOffer(missing, q));
            _ = try checkOffer(trial.issued, q);
            const left = try derive(r, .{ .profile = profile, .visible = 1 });
            const right = try derive(r, .{ .profile = profile, .visible = 2 });
            for ([_]Trial{ left, right }, 1..) |other, visible| {
                try equal(39, other.table.states);
                pairs += other.pairs;
                try changedPromise(full, .{ .profile = profile, .visible = visible });
            }
            try crossed(r, left, right);
        }
        if (profile == .inspect) {
            const muted = Query{ .profile = .inspect, .visible = 1 };
            const hidden = try derive(r, muted);
            try equal(trial.table, hidden.table);
            try std.testing.expectError(error.WrongBinding, checkOffer(hidden.issued, q));
            const changed = try r.arena.dupe(u8, hidden.issued);
            changed[7] ^= 3;
            try std.testing.expectError(error.WrongDemand, checkOffer(changed, muted));
            _ = try checkOffer(hidden.issued, muted);
            var duplicate = trial.table;
            try equal(duplicate.entries[0], duplicate.entries[1]);
            const rows = try r.arena.alloc(Row, states + 1);
            @memcpy(rows[0..states], duplicate.rows);
            rows[states] = rows[duplicate.entries[0]];
            rows[states].class = states;
            duplicate.rows = rows;
            duplicate.states += 1;
            duplicate.entries[1] = states;
            var sim: Simulation = .{};
            try sim.check(duplicate, q, false);
            try std.testing.expectError(error.RedundantRows, sim.minimum(duplicate, .xor));
        }
    }
    try equal(10779, pairs);
    try authoredBodies(r);
    return "Checked 10,752 baseline owner decisions and 512 races per receipt promise.\n" ++
        "Replayed witnesses for 10,779 pairs of reachable rows across six profiles.\n" ++
        "Checked 10,752 protocol edges per arm and " ++
        "128 fixed-dispatch disagreements per changed promise.\n" ++
        "Checked two more Boolean bodies under both receipt promises.\n";
}
