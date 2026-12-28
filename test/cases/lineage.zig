const std = @import("std");
const praxis = @import("praxis");
const oracle = @import("oracle");
const control = @import("conventional");
const language = praxis.language;
const check = praxis.check;
const run = praxis.run;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

const ids = [_]u8{ 0, 1, 2, 3 };
const replies = [_]u8{ 0, 1 };

fn bit(i: u8) u8 {
    return @as(u8, 1) << @intCast(i);
}

fn open(i: usize) oracle.State {
    return .{ .x = @intCast(i / 16), .allowed = @intCast(i % 16) };
}

fn converter(id: u8) language.Converter {
    return .{ .values = .{ @intCast(oracle.apply(id, 0)), @intCast(oracle.apply(id, 1)) } };
}

fn restorePartial(partial: language.Residual) !language.Residual {
    var bytes: [language.record_size]u8 = undefined;
    return language.Residual.restore(try partial.freeze(&bytes));
}

test "P1.5 C the unfilled port specializes in either order for all 256 assignments" {
    const term = language.Term.xor();
    const port = try praxis.law.derive(term);
    var count: usize = 0;
    for (0..64) |i| {
        const state = open(i);
        const unfilled = try language.Residual.enter(term, @intCast(state.allowed));
        const first = try restorePartial(try unfilled.bind(.first, converter(state.x)));
        const ys = port.bindFirst(state.x, state.allowed);
        try equal(state.view(), ys);
        try equal(ys, (try first.status()).missing_second);
        for (ids) |y| {
            const second = try restorePartial(try unfilled.bind(.second, converter(y)));
            const xs = port.bindSecond(y, state.allowed);
            try equal(xs, (try second.status()).missing_first);
            var fits = true;
            var demand: u8 = 0;
            for (replies) |r| {
                const z = oracle.result(state.x, y, r);
                demand |= bit(2 * r + z);
                if (state.allowed & bit(2 * r + z) == 0) fits = false;
            }
            try equal(demand, port.demands[state.x][y]);
            try equal(fits, ys & bit(y) != 0);
            try equal(fits, xs & bit(state.x) != 0);
            try equal(fits, control.fits(state.x, y, state.allowed));
            try equal(fits, port.fits(state.x, y, state.allowed));
            if (!fits) {
                try expectError(error.Blocked, first.bind(.second, converter(y)));
                try expectError(error.Blocked, second.bind(.first, converter(state.x)));
                continue;
            }
            count += 1;
            const xy = try first.bind(.second, converter(y));
            const yx = try second.bind(.first, converter(state.x));
            try equal(xy, yx);
            for (replies) |r| {
                const result = try xy.respond(@intCast(r));
                try equal(oracle.result(state.x, y, r), (try result.status()).returned);
            }
        }
    }
    try equal(64, count);
}

const Counts = [3]u32;

const Trial = struct {
    promise: language.Promise,
    actions: u16,
    rounds: []const Counts,
    raw_edges: usize,
    emitted_edges: usize,
};

const inspect = Trial{
    .promise = .{ .profile = .inspect },
    .actions = 0,
    .rounds = &.{.{ 10, 0, 0 }},
    .raw_edges = 0,
    .emitted_edges = 0,
};

const activate = Trial{
    .promise = .{ .profile = .activate },
    .actions = 10,
    .rounds = &.{ .{ 10, 1, 1 }, .{ 10, 16, 16 }, .{ 37, 16, 16 } },
    .raw_edges = 2560,
    .emitted_edges = 690,
};

const remove = Trial{
    .promise = .{ .profile = .remove },
    .actions = 14,
    .rounds = &.{ .{ 10, 1, 1 }, .{ 37, 16, 16 } },
    .raw_edges = 3584,
    .emitted_edges = 966,
};

const amend = Trial{
    .promise = .{ .profile = .amend },
    .actions = 18,
    .rounds = &.{ .{ 10, 1, 1 }, .{ 49, 16, 16 }, .{ 64, 16, 16 } },
    .raw_edges = 4608,
    .emitted_edges = 1728,
};

fn observeOne(visible: u2) Trial {
    return .{
        .promise = .{ .profile = .activate, .visible = visible },
        .actions = 10,
        .rounds = &.{ .{ 10, 1, 1 }, .{ 10, 8, 12 }, .{ 19, 8, 12 } },
        .raw_edges = 2560,
        .emitted_edges = 390,
    };
}

const Fixture = struct {
    plan: *const check.CheckedPlan,
    encoder: praxis.compiler.Encoder,

    fn entry(self: *const Fixture, i: usize) !run.Entry {
        const state = open(i);
        return self.encoder.entry(state.x, state.allowed);
    }

    fn enter(self: *const Fixture, i: usize) !run.Cut {
        return run.enter(self.plan, try self.entry(i));
    }
};

fn sameThrough(trial: Trial, depth: usize, a: oracle.State, b: oracle.State) bool {
    const Frame = struct {
        depth: usize,
        a: oracle.State,
        b: oracle.State,
        action_index: usize,
    };
    const depth_max: usize = 16;
    std.debug.assert(depth < depth_max);
    if (a.view() != b.view()) return false;
    if (depth == 0) return true;
    var stack: [depth_max]Frame = undefined;
    stack[0] = .{ .depth = depth, .a = a, .b = b, .action_index = 0 };
    var sp: usize = 1;
    while (sp > 0) {
        const frame = &stack[sp - 1];
        if (frame.action_index >= trial.actions) {
            sp -= 1;
            continue;
        }
        const action = oracle.action(@intCast(frame.action_index));
        frame.action_index += 1;
        const left = oracle.step(frame.a, action);
        const right = oracle.step(frame.b, action);
        const left_code = outputCode(left.output, trial.promise.visible);
        const right_code = outputCode(right.output, trial.promise.visible);
        if (left_code != right_code) return false;
        if (left.state.view() != right.state.view()) return false;
        if (frame.depth > 1) {
            std.debug.assert(sp < depth_max);
            stack[sp] = .{
                .depth = frame.depth - 1,
                .a = left.state,
                .b = right.state,
                .action_index = 0,
            };
            sp += 1;
        }
    }
    return true;
}

fn histories() ![256]oracle.State {
    var raw: [256]oracle.State = undefined;
    var n: usize = 64;
    for (0..64) |i| {
        raw[i] = open(i);
        for (ids) |y| {
            const activation = oracle.step(raw[i], .{ .activate = y });
            if (activation.output != .ack) continue;
            raw[n] = activation.state;
            n += 1;
        }
    }
    try equal(128, n);
    for (raw[64..128]) |armed| for (replies) |r| {
        raw[n] = oracle.step(armed, .{ .reply = r }).state;
        n += 1;
    };
    return raw;
}

fn load(trial: Trial) !Fixture {
    var product = try praxis.compiler.compile(alloc, language.Term.xor(), trial.promise, .{});
    defer product.deinit();
    const encoder = try product.encoder();
    const quotient = product.quotient;
    try equal(trial.rounds.len, quotient.rounds.len);
    const raw = try histories();
    for (trial.rounds, quotient.rounds, 0..) |expected, round, depth| {
        try equal(expected[0] + expected[1] + expected[2], round.count);
        try equal(if (trial.actions == 0) @as(usize, 64) else 256, round.classes.len);
        var seen: [256]bool = @splat(false);
        var counts: Counts = @splat(0);
        for (round.classes, 0..) |class, i| {
            try expect(class < round.count);
            for (raw[0..i], 0..) |other, j| {
                try equal(sameThrough(trial, depth, raw[i], other), class == round.classes[j]);
            }
            if (!seen[class]) {
                seen[class] = true;
                counts[@backingInt(raw[i].phase)] += 1;
            }
        }
        try equal(expected, counts);
    }
    const bytes = try check.encode(alloc, quotient.machine, product.binding);
    defer alloc.free(bytes);
    const plan = try check.admit(alloc, bytes, encoder.identity, .{});
    errdefer plan.deinit();
    try equal(trial.actions, plan.machine().action_count);
    try equal(trial.emitted_edges, plan.machine().edges.len);
    try equal(quotient.rounds[quotient.rounds.len - 1].count, plan.machine().states.len);
    return .{ .plan = plan, .encoder = encoder };
}

fn restored(plan: *const check.CheckedPlan, cut: run.Cut) !run.Cut {
    var bytes: [run.cut_size]u8 = undefined;
    const saved = try run.freeze(plan, cut, &bytes);
    const decoded = try run.restore(plan, saved);
    try equal(cut, decoded);
    return decoded;
}

fn outputCode(output: oracle.Output, visible: u2) u32 {
    return switch (output) {
        .ack => 1,
        .blocked => 2,
        .conflict => 3,
        .refused => 4,
        .ok => 5,
        .receipt => |receipt| 6 + 3 * receipt.r +
            (if (visible & bit(receipt.r) == 0) @as(u8, 2) else receipt.z),
    };
}

fn observe(fixture: *const Fixture, i: usize, w: oracle.Separator) !u32 {
    const plan = fixture.plan;
    var cut = try fixture.enter(i);
    for (ids) |atom| {
        if (w.additions & bit(atom) == 0) continue;
        const edit = try run.step(plan, cut, 14 + atom);
        try equal(5, edit.output);
        cut = edit.cut;
    }
    const reply = w.reply orelse return (try run.view(plan, cut)).view & bit(w.policy);
    const armed = try run.step(plan, cut, w.policy);
    try equal(1, armed.output);
    return (try run.step(plan, armed.cut, 4 + reply)).output;
}

fn checkSeparators(trial: Trial, fixture: *const Fixture) !void {
    for (0..64) |i| for (0..i) |j| {
        const witness = oracle.separate(
            @intCast(i),
            @intCast(j),
            trial.actions != 0,
            trial.actions == 18,
        );
        try equal(witness == null, fixture.encoder.classes[i] == fixture.encoder.classes[j]);
        if (witness) |w| {
            const left = try observe(fixture, i, w);
            const right = try observe(fixture, j, w);
            try expect(left != right);
        }
    };
}

const Node = struct {
    raw: oracle.State,
    manual: control.History,
    cut: run.Cut,
};

const Frontier = struct {
    nodes: [256]Node = undefined,
    len: usize = 0,

    fn visit(self: *Frontier, next: Node) !void {
        try equal(next.raw.x, next.manual.x);
        try equal(next.raw.allowed, next.manual.allowed);
        try equal(next.raw.view(), next.manual.view());
        switch (next.manual.accepted) {
            .open => try equal(oracle.Phase.open, next.raw.phase),
            .armed => |y| try equal(next.raw.y, y),
            .done => |done| {
                try equal(next.raw.y, done.y);
                try equal(next.raw.r, done.r);
                try equal(6 + 3 * done.r + oracle.result(next.raw.x, done.y, done.r), done.receipt);
            },
        }
        for (self.nodes[0..self.len]) |previous| {
            if (std.meta.eql(previous.raw, next.raw)) {
                try equal(previous.manual, next.manual);
                try equal(previous.cut, next.cut);
                return;
            }
        }
        try expect(self.len < self.nodes.len);
        self.nodes[self.len] = next;
        self.len += 1;
    }
};

fn simulate(trial: Trial, fixture: *const Fixture) !void {
    const plan = fixture.plan;
    var frontier = Frontier{};
    for (0..64) |i| {
        const state = open(i);
        try frontier.visit(.{
            .raw = state,
            .manual = .{ .x = state.x, .allowed = state.allowed },
            .cut = try fixture.enter(i),
        });
    }
    var reached: [256]bool = @splat(false);
    var phases: Counts = @splat(0);
    var raw_edges: usize = 0;
    var manual_disagreements: usize = 0;
    var cursor: usize = 0;
    while (cursor < frontier.len) : (cursor += 1) {
        const node = frontier.nodes[cursor];
        const cut = try restored(plan, node.cut);
        const observed = try run.view(plan, cut);
        const sort = @backingInt(node.raw.phase);
        errdefer std.debug.print(
            "entry {d}, raw {any}, class {d}\n",
            .{ cursor, node.raw, cut.class },
        );
        try equal(sort, observed.sort);
        try equal(node.raw.view(), observed.view);
        phases[sort] += 1;
        reached[cut.class] = true;
        try expectError(error.InvalidAction, run.step(plan, cut, trial.actions));
        for (0..trial.actions) |j| {
            const action: u8 = @intCast(j);
            errdefer std.debug.print("action {d}\n", .{action});
            const expected = oracle.step(node.raw, oracle.action(action));
            const output = outputCode(expected.output, trial.promise.visible);
            var manual = node.manual;
            const reported = try manual.dispatch(trial.actions, action);
            try equal(outputCode(expected.output, 3), reported);
            if (reported != output) manual_disagreements += 1;
            const step = try run.step(plan, cut, action);
            try equal(output, step.output);
            try frontier.visit(.{ .raw = expected.state, .manual = manual, .cut = step.cut });
            raw_edges += 1;
        }
    }
    for (reached[0..plan.machine().states.len]) |seen| try expect(seen);
    try equal(if (trial.actions == 0) Counts{ 64, 0, 0 } else Counts{ 64, 64, 128 }, phases);
    try equal(trial.raw_edges, raw_edges);
    try equal(if (trial.promise.visible == 3) @as(usize, 0) else 128, manual_disagreements);
}

test "P1.5 C and F independent BFS covers 10752 raw edges and exercises separating witnesses" {
    for ([_]Trial{ inspect, activate, remove, amend }) |trial| {
        const fixture = try load(trial);
        defer fixture.plan.deinit();
        try simulate(trial, &fixture);
        try checkSeparators(trial, &fixture);
    }
}

fn unchanged(plan: *const check.CheckedPlan, cut: run.Cut, action: u16, output: u32) !void {
    const attempt = try run.step(plan, cut, action);
    try equal(output, attempt.output);
    try equal(cut, attempt.cut);
}

fn replayChecks(plan: *const check.CheckedPlan, armed: run.Cut, x: u8, y: u8) !void {
    const resumed = try restored(plan, armed);
    for ([_]run.Cut{ armed, resumed }) |cut| {
        try equal(1, (try run.view(plan, cut)).sort);
        try unchanged(plan, cut, y, 1);
        try unchanged(plan, cut, y ^ 1, 3);
        try unchanged(plan, cut, 6 + y, 4);
    }
    for (replies) |r| {
        const receipt = 6 + 3 * r + oracle.result(x, y, r);
        const done = try run.step(plan, resumed, 4 + r);
        try equal(receipt, done.output);
        for ([_]run.Cut{ done.cut, try restored(plan, done.cut) }) |cut| {
            try equal(2, (try run.view(plan, cut)).sort);
            try unchanged(plan, cut, y, 1);
            try unchanged(plan, cut, y ^ 1, 3);
            try unchanged(plan, cut, 4 + r, receipt);
            try unchanged(plan, cut, 4 + (r ^ 1), 3);
            try unchanged(plan, cut, 6 + y, 4);
        }
    }
}

test "P1.5 C 512 proposal races detect stale acceptance and blanket invalidation" {
    const fixture = try load(amend);
    defer fixture.plan.deinit();
    const plan = fixture.plan;
    var blocked: usize = 0;
    var changed: usize = 0;
    var idempotent: usize = 0;
    var newly_eligible: usize = 0;
    var stale_accepts: usize = 0;
    var blanket_rejects: usize = 0;
    for (0..64) |i| {
        const state = open(i);
        const original = try fixture.enter(i);
        const menu = (try run.view(plan, original)).view;
        try equal(state.view(), menu);
        for (ids) |y| {
            const proposed = menu & bit(y) != 0;
            const before = try run.step(plan, original, y);
            if (proposed) {
                try equal(1, before.output);
            } else {
                try equal(2, before.output);
                try equal(original, before.cut);
            }
            for (10..18) |j| {
                const edit: u8 = @intCast(j);
                errdefer std.debug.print(
                    "raw {any}, proposal {d}, edit {d}\n",
                    .{ state, y, edit },
                );
                const current = oracle.step(state, oracle.action(edit)).state;
                const expected = oracle.step(current, .{ .activate = y });
                const update = try run.step(plan, if (proposed) original else before.cut, edit);
                try equal(5, update.output);
                try equal(current.view(), (try run.view(plan, update.cut)).view);
                const accepted = try run.step(plan, update.cut, y);
                try equal(outputCode(expected.output, 3), accepted.output);
                if (!proposed) {
                    if (expected.output == .ack) newly_eligible += 1;
                    continue;
                }

                if (before.output == 1 and expected.output == .blocked) stale_accepts += 1;
                const blanket = if (update.cut.class == original.class) before.output else 2;
                if (blanket == 2 and expected.output == .ack) blanket_rejects += 1;
                if (expected.output == .blocked) {
                    blocked += 1;
                    try equal(update.cut, accepted.cut);
                    try expect(edit < 14);
                    const recovery = try run.step(plan, try restored(plan, accepted.cut), edit + 4);
                    try equal(original, recovery.cut);
                    try equal(1, (try run.step(plan, recovery.cut, y)).output);
                } else {
                    if (state.allowed == current.allowed) idempotent += 1 else changed += 1;
                    try replayChecks(plan, accepted.cut, state.x, y);
                }
            }
        }
    }
    try equal(128, blocked);
    try equal(128, changed);
    try equal(256, idempotent);
    try equal(128, newly_eligible);
    try equal(128, stale_accepts);
    try equal(128, blanket_rejects);
}

fn activateZero(fixture: *const Fixture, i: usize, r: u8) !u32 {
    const armed = try run.step(fixture.plan, try fixture.enter(i), 0);
    try equal(1, armed.output);
    return (try run.step(fixture.plan, try restored(fixture.plan, armed.cut), 4 + r)).output;
}

test "§2.8 an old class loses a distinction required by a real continuation" {
    const menus = try load(inspect);
    defer menus.plan.deinit();
    const calls = try load(activate);
    defer calls.plan.deinit();
    const edits = try load(amend);
    defer edits.plan.deinit();

    try equal(menus.encoder.classes[5], menus.encoder.classes[16 * 3 + 10]);
    try equal(6, try activateZero(&calls, 5, 0));
    try equal(7, try activateZero(&calls, 16 * 3 + 10, 0));

    try equal(calls.encoder.classes[0], calls.encoder.classes[1]);
    const a = try run.step(edits.plan, try edits.enter(0), 16);
    const b = try run.step(edits.plan, try edits.enter(1), 16);
    try equal(5, a.output);
    try equal(5, b.output);
    try equal(0, (try run.view(edits.plan, a.cut)).view);
    try equal(1, (try run.view(edits.plan, b.cut)).view);
}

fn checkCrossing(old: *const Fixture, new: *const Fixture, r: u8) !void {
    const first = 15;
    const second = 16 * (2 - r) + 15;
    try equal(old.encoder.classes[first], old.encoder.classes[second]);
    try expect(new.encoder.classes[first] != new.encoder.classes[second]);
    try equal(8 + 3 * r, try activateZero(old, first, r));
    try equal(8 + 3 * r, try activateZero(old, second, r));
    try equal(6 + 3 * r, try activateZero(new, first, r));
    try equal(7 + 3 * r, try activateZero(new, second, r));

    var fail = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    for (0..64) |i| {
        const wrong = try old.entry(i);
        try expectError(error.WrongPlan, run.enter(new.plan, wrong));
        try expectError(error.WrongPlan, praxis.host.start(fail.allocator(), new.plan, wrong));
    }

    const live = try praxis.host.start(alloc, new.plan, try new.entry(second));
    defer live.session.deinit();
    try equal(
        (try run.view(old.plan, try old.enter(second))).view,
        (try live.session.view(live.handle)).view,
    );
    try equal(1, (try live.session.submit(live.handle, .{ .action = .{ .activate = 0 } })).output);
    try equal(
        7 + 3 * r,
        (try live.session.submit(live.handle, .{ .action = .{ .reply = @intCast(r) } })).output,
    );

    const cut = try old.enter(first);
    try expectError(error.WrongPlan, run.step(new.plan, cut, 0));
    var bytes: [run.cut_size]u8 = undefined;
    const saved = try run.freeze(old.plan, cut, &bytes);
    try expectError(error.WrongPlan, run.restore(new.plan, saved));
    try equal(cut, try run.restore(old.plan, saved));
}

test "P1.5 E one premise swaps which receipts survive in two incompatible 39-class plans" {
    const left = try load(observeOne(1));
    defer left.plan.deinit();
    const right = try load(observeOne(2));
    defer right.plan.deinit();
    try simulate(observeOne(1), &left);
    try simulate(observeOne(2), &right);
    try expect(!std.meta.eql(left.plan.identity().binding, right.plan.identity().binding));
    try checkCrossing(&left, &right, 1);
    try checkCrossing(&right, &left, 0);

    var product = try praxis.compiler.compile(
        alloc,
        language.Term.xor(),
        observeOne(1).promise,
        .{},
    );
    defer product.deinit();
    var substituted = product;
    substituted.quotient.machine = right.plan.machine();
    try expectError(error.InvalidCertificate, substituted.identity());
    try expectError(error.InvalidCertificate, substituted.entry(2, 15));
    try equal(left.plan.identity(), try product.identity());
}

test "retained entry works with another admission of identical content after product destruction" {
    const entry = blk: {
        var product = try praxis.compiler.compile(
            alloc,
            language.Term.xor(),
            observeOne(1).promise,
            .{},
        );
        defer product.deinit();
        break :blk try product.entry(2, 15);
    };
    const copy = try load(observeOne(1));
    defer copy.plan.deinit();
    try equal(try copy.enter(47), try run.enter(copy.plan, entry));
    const live = try praxis.host.start(alloc, copy.plan, entry);
    defer live.session.deinit();
    try equal(1, (try live.session.submit(live.handle, .{ .action = .{ .activate = 0 } })).output);
    try equal(7, (try live.session.submit(live.handle, .{ .action = .{ .reply = 0 } })).output);
}

test "only fresh activations and replies consume their keys across the four protocol graphs" {
    const rules = praxis.law.protocol;
    const raw = try histories();
    var edges: usize = 0;
    var consumed = [_]usize{ 0, 0 };
    for ([_]Trial{ inspect, activate, remove, amend }) |trial| {
        for (raw) |state| for (trial.promise.profile.tests(), 0..) |event, i| {
            const expected = oracle.step(state, oracle.action(@intCast(i)));
            const fresh = switch (state.phase) {
                .open => rules.open(@intCast(state.allowed), @intCast(state.view()), event) == .arm,
                .armed, .terminal => rules.bound(
                    @intCast(state.y),
                    if (state.phase == .armed) null else @intCast(state.r),
                    event,
                ) == .consume,
            };
            try equal(state.phase != expected.state.phase, fresh);
            if (fresh) {
                try expect(event.role() == .caller);
                const key = event.key() orelse return error.MissingKey;
                try equal(@backingInt(state.phase), key);
                consumed[key] += 1;
            }
            edges += 1;
        };
    }
    try equal(10752, edges);
    try equal([_]usize{ 192, 384 }, consumed);
}
