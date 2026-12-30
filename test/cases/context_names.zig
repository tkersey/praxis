const std = @import("std");
const source = @import("oracle").names;
const control = @import("conventional").names;
const equal = std.testing.expectEqual;
const same = std.testing.expectEqualDeep;
const reject = std.testing.expectError;

const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const alloc = std.testing.allocator;
const bindings = [_]Dialog.Name{@splat('N')};
const capacity = p.run.context.Capacity{
    .frames = 6,
    .values = 64,
    .closures = 16,
    .cells = 0,
    .records = 32,
};

const member = d.Block{
    .signature = 5,
    .capture = .names,
    .body = &.{
        .{ .project = .{ .value = 1, .right = false } },
        .{ .project = .{ .value = 1, .right = true } },
        .{ .same_name = .{ 0, 2 } },
        .{ .same_name = .{ 0, 3 } },
        .{ .negate = 4 },
        .{ .negate = 5 },
        .{ .both = .{ 6, 7 } },
        .{ .negate = 8 },
    },
    .result = 9,
};

fn computation(comptime policy: source.Policy) d.Block {
    const decision = switch (policy) {
        .all => 14,
        .known => 8,
        .diagonal => 13,
    };
    return .{
        .signature = 2,
        .body = &.{
            .{ .close = .{ .block = 9, .capture = 0 } },
            .{ .literal = false },
            .{ .request = .{ .site = 0, .payload = 2, .repeatable = true } },
            .{ .project = .{ .value = 3, .right = false } },
            .{ .project = .{ .value = 3, .right = true } },
            .{ .call = .{ 1, 4 } },
            .{ .call = .{ 1, 5 } },
            .{ .both = .{ 6, 7 } },
            .{ .same_name = .{ 4, 5 } },
            .{ .negate = 8 },
            .{ .negate = 9 },
            .{ .both = .{ 10, 11 } },
            .{ .negate = 12 },
            .{ .literal = true },
            .{ .perform = decision },
            .{ .pick_name = .{ .condition = 15, .yes = 5, .no = 4 } },
            .{ .pair = .{ .product = 0, .left = 15, .right = 16 } },
            .{ .observe = 17 },
        },
        .result = 17,
    };
}

const root = d.Block{
    .signature = 0,
    .body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .close = .{ .block = 3 } },
        .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
        .{ .observe = 3 },
        .{ .project = .{ .value = 3, .right = true } },
        .{ .project = .{ .value = 5, .right = false } },
    },
    .result = 6,
};

const install = d.Block{
    .signature = 1,
    .body = &.{
        .{ .close = .{ .block = 2 } },
        .{ .close = .{ .block = 4 } },
        .{ .close = .{ .block = 6 } },
        .{ .close = .{ .block = 7 } },
        .{ .close = .{ .block = 5 } },
        .{ .close = .{ .block = 8 } },
        .{ .interpret = .{
            .body = 1,
            .argument = 0,
            .clause = 2,
            .on_return = 3,
            .on_bare = 4,
            .successor = 5,
            .on_successor = 6,
        } },
    },
    .result = 7,
};

const identity = d.Block{ .signature = 3, .body = &.{}, .result = 0 };
const deep = d.Block{ .signature = 4, .body = &.{
    .{ .byte = 1 },
    .{ .pair = .{ .product = 1, .left = 1, .right = 0 } },
    .{ .observe = 2 },
}, .result = 2 };
const bare = d.Block{ .signature = 4, .body = &.{
    .{ .observe = 0 },
    .{ .byte = 2 },
    .{ .pair = .{ .product = 1, .left = 2, .right = 0 } },
}, .result = 3 };

fn successor(comptime marker: bool) d.Block {
    return .{ .signature = 4, .body = &.{
        .{ .literal = marker },
        .{ .pair = .{ .product = 2, .left = 0, .right = 1 } },
        .{ .observe = 2 },
        .{ .project = .{ .value = 2, .right = true } },
        .{ .require_true = 4 },
        .{ .project = .{ .value = 2, .right = false } },
        .{ .byte = 3 },
        .{ .pair = .{ .product = 1, .left = 7, .right = 6 } },
    }, .result = 8 };
}

fn program(comptime policy: source.Policy, comptime marker: bool) d.Program {
    const intermediate = d.Sort{ .record = 0 };
    const final = d.Sort{ .record = 1 };
    return .{
        .products = &.{
            .{ .left = .bit, .right = .name },
            .{ .left = .byte, .right = intermediate },
            .{ .left = intermediate, .right = .bit },
        },
        .signatures = &.{
            .{ .input = .names, .output = .bit, .requests = true },
            .{ .input = .names, .output = final, .requests = true, .performs = true },
            .{ .input = .names, .output = intermediate, .requests = true, .performs = true },
            .{ .input = .bit, .output = .bit },
            .{ .input = intermediate, .output = final },
            .{ .input = .name, .output = .bit },
        },
        .blocks = &.{
            root, install, computation(policy), identity, identity, identity,
            deep, bare,    successor(marker),   member,
        },
        .replies = &.{.names},
    };
}

fn emit(a: std.mem.Allocator, policy: source.Policy, comptime marker: bool) !*const Checked {
    const code = switch (policy) {
        inline else => |selected| comptime program(selected, marker),
    };
    return Checked.issueRuntime(a, code, .{}, .{
        .promise = "opaque names",
        .rules = "literal",
        .observations = "body, recipient, resumed value and answer",
        .dependencies = "",
    }, 4096);
}

fn issue(policy: source.Policy, comptime marker: bool) !*const Checked {
    const issuer = try emit(alloc, policy, marker);
    defer issuer.deinit();
    const image = issuer.runtime().?;
    return p.check.context.admit(alloc, image.bytes, image.identity, .{});
}

const atoms = source.atoms;
const policies = [_]source.Policy{ .all, .known, .diagonal };
const routes = [_]source.Route{ .deep, .bare, .successor };
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    var output = try std.Io.Dir.cwd().createFileAtomic(init.io, args[1], .{ .replace = true });
    defer output.deinit(init.io);
    for (policies) |policy| {
        const checked = try emit(init.gpa, policy, true);
        defer checked.deinit();
        const image = checked.runtime() orelse return error.MissingRuntime;
        try output.file.writeStreamingAll(init.io, image.bytes);
        for (atoms) |a| {
            for (atoms) |b| {
                const names = pairOf(a, b);
                const guest = try Dialog.startNames(init.gpa, checked, names, &bindings, capacity);
                defer guest.deinit();
                const trial = try guest.capture(try wait(guest));
                const cut = try trial.checkpoint(init.gpa, 4096);
                defer cut.deinit();
                try output.file.writeStreamingAll(init.io, cut.bytes);
            }
        }
    }
    try output.replace(init.io);
}
const Path = enum { uninterrupted, restored };
const Assignment = [4]source.Name;

fn name(atom: source.Name) control.Name {
    return @fromBackingInt(@backingInt(atom));
}

fn route(path: source.Route) control.Route {
    return switch (path) {
        .deep => .deep,
        .bare => .bare,
        .successor => .successor,
    };
}

fn capture(request: source.Request) !control.Request {
    var scope: control.Scope = .{};
    const a = try scope.bind('a', name(request.a));
    const b = try scope.bind('b', name(request.b));
    return .{
        .scope = scope,
        .capture = .{ .slots = .{ a, b } },
        .policy = switch (request.policy) {
            .all => .all,
            .known => .known,
            .diagonal => .diagonal,
        },
        .route = route(request.route),
        .occurrence = request.occurrence,
        .require_apart = request.require_apart,
    };
}

fn body(result: source.Body) control.Body {
    return .{ .accepted = result.accepted, .chosen = name(result.chosen) };
}

fn answer(result: source.Answer) control.Answer {
    return .{ .route = route(result.route), .body = body(result.body) };
}

fn compare(expected: source.History, actual: control.Result) !void {
    const block: u8 = switch (expected.request.route) {
        .deep => 4,
        .bare => 3,
        .successor => 5,
    };
    try equal(block, actual.performed.block);
    try equal(expected.body.accepted, actual.performed.payload);
    try equal(name(expected.reply.x), actual.reply.x);
    try equal(name(expected.reply.y), actual.reply.y);
    try same(body(expected.body), actual.body);
    const resumed: control.Resumed = switch (expected.resumed) {
        .deep => |value| .{ .deep = answer(value) },
        .bare => |value| .{ .bare = body(value) },
        .successor => |next| .{ .successor = .{
            .body = body(next.body),
            .marker = next.marker,
        } },
    };
    try same(resumed, actual.resumed);
    try same(answer(expected.answer), actual.answer);
}

const Trial = struct {
    request: source.Request,
    pending: control.Pending,

    fn start(request: source.Request, path: Path) !Trial {
        try request.validate();
        const frame = try capture(request);
        const pending = try frame.wait();
        if (path == .uninterrupted) return .{ .request = request, .pending = pending };
        const saved = try pending.checkpoint();
        try same(frame, saved);
        return .{ .request = request, .pending = try saved.wait() };
    }

    fn reply(self: *Trial, pair: source.Pair) !source.History {
        const occurrence = self.request.occurrence;
        const expected = try self.request.reply(occurrence, pair);
        const input = control.Pair{ .x = name(pair.x), .y = name(pair.y) };
        const actual = try self.pending.reply(occurrence, input);
        try compare(expected, actual);
        return expected;
    }
};

fn run(values: Assignment, policy: source.Policy, mode: source.Route, path: Path) !source.History {
    var trial = try Trial.start(.{
        .a = values[0],
        .b = values[1],
        .policy = policy,
        .route = mode,
        .occurrence = 37,
    }, path);
    return trial.reply(.{ .x = values[2], .y = values[3] });
}

fn atomOf(value: source.Name) Dialog.Atom {
    return @fromBackingInt(@backingInt(value));
}

fn pairOf(x: source.Name, y: source.Name) Dialog.Names {
    return .{ .x = atomOf(x), .y = atomOf(y) };
}

fn nextEvent(guest: *Dialog) !Dialog.Event {
    var fuel: usize = 128;
    return guest.pumpObserved(&fuel);
}

fn wait(guest: *Dialog) !Dialog.Request {
    const request = switch (try nextEvent(guest)) {
        .request => |r| r,
        else => return error.MissingRequest,
    };
    try equal(bindings[0], request.name);
    try equal(.names, request.reply_kind);
    try equal(false, request.payload);
    try equal(false, request.nested);
    return request;
}

fn observed(guest: *Dialog) !Dialog.Observation {
    return switch (try nextEvent(guest)) {
        .observed => |value| value,
        else => error.MissingObservation,
    };
}

fn record(value: Dialog.Observation, product: usize) !*const Dialog.Record {
    if (value != .record) return error.RecordExpected;
    try equal(product, value.record.product());
    return value.record;
}

fn checkBody(expected: source.Body, value: Dialog.Observation) !void {
    const row = try record(value, 0);
    try equal(Dialog.Observation{ .bit = expected.accepted }, row.left());
    try equal(Dialog.Observation{ .name = atomOf(expected.chosen) }, row.right());
}

fn checkAnswer(expected: source.Answer, value: Dialog.Observation) !void {
    const row = try record(value, 1);
    const tag: u8 = switch (expected.route) {
        .deep => 1,
        .bare => 2,
        .successor => 3,
    };
    try equal(Dialog.Observation{ .byte = tag }, row.left());
    try checkBody(expected.body, row.right());
}

fn checkTrace(expected: source.History, guest: *Dialog) !void {
    const receiver: usize = switch (expected.request.route) {
        .deep => 4,
        .bare => 3,
        .successor => 5,
    };
    const event = try nextEvent(guest);
    if (event != .performed) return error.MissingRecipient;
    try equal(receiver, event.performed.block);
    try equal(expected.body.accepted, event.performed.payload);
    try checkBody(expected.body, try observed(guest));
    const resumed = try observed(guest);
    switch (expected.resumed) {
        .deep => |original| try checkAnswer(original, resumed),
        .bare => |value| try checkBody(value, resumed),
        .successor => |next| {
            const row = try record(resumed, 2);
            try checkBody(next.body, row.left());
            try equal(Dialog.Observation{ .bit = next.marker }, row.right());
        },
    }
    try checkAnswer(expected.answer, try observed(guest));
    try equal(Dialog.Event{ .returned = expected.answer.body.accepted }, try nextEvent(guest));
}

const Histories = [routes.len]source.History;

fn compareRoutes(
    a: std.mem.Allocator,
    trial: *const Dialog.Trial,
    values: Assignment,
    policy: source.Policy,
    path: Path,
) !Histories {
    const reply = Dialog.Reply{ .names = pairOf(values[2], values[3]) };
    var histories: Histories = undefined;
    for (routes, &histories) |mode, *history| {
        history.* = try run(values, policy, mode, path);
        const guest = switch (mode) {
            .deep => try trial.forkReply(a, reply, null, capacity),
            .bare => try trial.forkShallow(a, reply, capacity),
            .successor => try trial.forkReply(a, reply, 0, capacity),
        };
        defer guest.deinit();
        try checkTrace(history.*, guest);
    }
    return histories;
}

fn compareGuest(
    checked: *const Checked,
    values: Assignment,
    policy: source.Policy,
    path: Path,
) !Histories {
    var memory: [32768]u8 align(16) = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&memory);
    const a = storage.allocator();
    const saved = blk: {
        const initial = pairOf(values[0], values[1]);
        const guest = try Dialog.startNames(a, checked, initial, &bindings, capacity);
        defer guest.deinit();
        const trial = try guest.capture(try wait(guest));
        if (path == .uninterrupted) return compareRoutes(a, trial, values, policy, path);
        break :blk try trial.checkpoint(a, 4096);
    };
    defer saved.deinit();
    const loaded = try Dialog.Trial.restore(a, checked, saved.bytes, saved.point, .{
        .capacity = capacity,
    });
    defer loaded.deinit();
    const copy = try loaded.trial().checkpoint(a, saved.bytes.len);
    defer copy.deinit();
    try std.testing.expectEqualSlices(u8, saved.bytes, copy.bytes);
    return compareRoutes(a, loaded.trial(), values, policy, path);
}

test "E2 covers every equality pattern uninterrupted and from a saved frame" {
    var executions: usize = 0;
    for (policies) |policy| {
        const checked = try issue(policy, true);
        defer checked.deinit();
        var counts: [2][3]usize = @splat(@splat(0));
        for (0..2) |b| {
            for (0..b + 2) |x| {
                for (0..@max(b, x) + 2) |y| {
                    const fresh: usize = @intFromBool(x > b);
                    counts[b][fresh + @intFromBool(y > b)] += 1;
                    const values: Assignment = .{ atoms[0], atoms[b], atoms[x], atoms[y] };
                    const direct = try compareGuest(checked, values, policy, .uninterrupted);
                    const restored = try compareGuest(checked, values, policy, .restored);
                    try same(direct, restored);
                    executions += 2 * routes.len;
                }
            }
        }
        try same([3]usize{ 1, 2, 2 }, counts[0]);
        try same([3]usize{ 4, 4, 2 }, counts[1]);
    }
    try equal(270, executions);
}

fn representative(values: Assignment) Assignment {
    var result: Assignment = undefined;
    var next: usize = 0;
    for (values, 0..) |atom, i| {
        for (values[0..i], 0..) |previous, j| {
            if (atom != previous) continue;
            result[i] = result[j];
            break;
        } else {
            result[i] = atoms[next];
            next += 1;
        }
    }
    return result;
}

test "E2 preserves the chosen name under all assignments of five atoms" {
    var checks: usize = 0;
    for (policies) |policy| {
        const checked = try issue(policy, true);
        defer checked.deinit();
        var fixed: usize = 0;
        for (0..625) |assignment| {
            var values: Assignment = undefined;
            var digits = assignment;
            for (&values) |*atom| {
                atom.* = atoms[digits % atoms.len];
                digits /= atoms.len;
            }
            const renamed = representative(values);
            if (std.mem.eql(source.Name, &values, &renamed)) fixed += 1;
            for (values, renamed, 0..) |atom, mapped, i| {
                for (0..i) |j| try equal(atom == values[j], mapped == renamed[j]);
            }
            const direct = try compareGuest(checked, values, policy, .restored);
            const canonical = try compareGuest(checked, renamed, policy, .restored);
            for (direct, canonical) |original, mapped| {
                try equal(original.body.accepted, mapped.body.accepted);
                for (values, renamed) |before, after| {
                    try equal(original.body.chosen == before, mapped.body.chosen == after);
                }
                checks += 1;
            }
        }
        try equal(15, fixed);
    }
    try equal(5625, checks);
}

fn recall(archive: []const source.History, pair: source.Pair) !source.History {
    for (archive) |entry| {
        if (entry.reply.x == pair.x and entry.reply.y == pair.y) return entry;
    }
    return error.MissingPair;
}

test "E2 an archive of old replies misses the two fresh patterns" {
    const request = source.Request{
        .a = atoms[0],
        .b = atoms[1],
        .policy = .diagonal,
        .route = .successor,
        .occurrence = 17,
    };
    var archive: [4]source.History = undefined;
    for (&archive, 0..) |*entry, i| {
        const pair = source.Pair{ .x = atoms[i / 2], .y = atoms[i % 2] };
        entry.* = try request.reply(17, pair);
    }
    for (archive) |entry| try same(entry, try recall(&archive, entry.reply));
    for (atoms[2..4]) |y| {
        var trial = try Trial.start(request, .restored);
        const pair = source.Pair{ .x = atoms[2], .y = y };
        try reject(error.MissingPair, recall(&archive, pair));
        const history = try trial.reply(pair);
        try equal(pair.x == pair.y, history.body.accepted);
        try equal(pair.x, history.body.chosen);
    }
}

test "E2 only the matching typed result and a true successor marker can return" {
    const values: Assignment = .{ atoms[0], atoms[0], atoms[2], atoms[3] };
    const result = try run(values, .all, .successor, .restored);
    try equal(atoms[3], result.resumed.successor.body.chosen);
    var next = control.Resumed{ .successor = .{ .body = body(result.body), .marker = false } };
    try reject(error.InvalidMarker, next.finish(.successor));
    next.successor.marker = true;
    try reject(error.WrongRoute, next.finish(.bare));
    try same(answer(result.answer), try next.finish(.successor));
    const wrong = control.Resumed{ .deep = answer(result.answer) };
    try reject(error.WrongRoute, wrong.finish(.deep));

    const invalid = try issue(.all, false);
    defer invalid.deinit();
    const initial = pairOf(values[0], values[1]);
    const guest = try Dialog.startNames(alloc, invalid, initial, &bindings, capacity);
    defer guest.deinit();
    const trial = try guest.capture(try wait(guest));
    const reply = Dialog.Reply{ .names = pairOf(values[2], values[3]) };
    const branch = try trial.forkReply(alloc, reply, 0, capacity);
    defer branch.deinit();
    const event = try nextEvent(branch);
    if (event != .performed) return error.MissingRecipient;
    try equal(5, event.performed.block);
    try checkBody(result.body, try observed(branch));
    const bad = try record(try observed(branch), 2);
    try checkBody(result.body, bad.left());
    try equal(Dialog.Observation{ .bit = false }, bad.right());
    try reject(error.RequirementFailed, nextEvent(branch));
}

test "E2 captured slots survive shadowing and substitution under a binder" {
    const request = source.Request{
        .a = atoms[0],
        .b = atoms[1],
        .policy = .known,
        .route = .bare,
        .occurrence = 52,
    };
    var frame = try capture(request);
    const outer = try frame.scope.resolve('a');
    const inner = try frame.scope.bind('a', name(atoms[2]));
    try equal(inner, try frame.scope.resolve('a'));
    try equal(name(atoms[0]), try frame.scope.lookup(outer));
    try equal(name(atoms[2]), try frame.scope.lookup(inner));
    try reject(error.Unbound, frame.scope.resolve('z'));
    const fourth = try frame.scope.bind('v', name(atoms[3]));
    try reject(error.FullScope, frame.scope.bind('w', name(atoms[4])));
    const pair = source.Pair{ .x = atoms[0], .y = atoms[1] };
    var pending = try frame.wait();
    const actual = try pending.reply(52, .{ .x = name(pair.x), .y = name(pair.y) });
    try compare(try request.reply(52, pair), actual);
    const term = control.Projection{ .slots = .{ outer, inner } };
    try same(term, try term.substitute(&.{ 0, 1, 2 }));
    try reject(error.Unbound, term.substitute(&.{ 1, 1 }));
    const lifted = try term.substitute(&.{ 1, 1, inner });
    const closed = try lifted.substitute(&.{ 0, 1, fourth });
    try same(try term.substitute(&.{ 1, 1, fourth }), closed);
    frame.capture = closed;
    var changed = try frame.wait();
    const response = try changed.reply(52, .{ .x = name(atoms[1]), .y = name(atoms[3]) });
    try same(control.Body{ .accepted = true, .chosen = name(atoms[3]) }, response.resumed.bare);
}

test "E2 aliasing and substitution can refute an apartness assumption at restore" {
    var request = source.Request{
        .a = atoms[0],
        .b = atoms[1],
        .policy = .known,
        .route = .deep,
        .occurrence = 27,
        .require_apart = true,
    };
    const pending = try (try capture(request)).wait();
    var saved = try pending.checkpoint();
    request.b = request.a;
    try reject(error.NotApart, request.validate());
    try reject(error.NotApart, (try capture(request)).wait());
    saved.capture = try saved.capture.substitute(&.{ 0, 0 });
    try reject(error.NotApart, saved.wait());
    saved.require_apart = false;
    request.require_apart = false;
    var valid = try saved.wait();
    const pair = source.Pair{ .x = request.a, .y = atoms[1] };
    const actual = try valid.reply(27, .{ .x = name(pair.x), .y = name(pair.y) });
    try compare(try request.reply(27, pair), actual);
    try equal(false, actual.body.accepted);
    saved.capture.slots[1] = 2;
    try reject(error.Unbound, saved.wait());
    saved.capture.slots[1] = 4;
    try reject(error.Unbound, saved.wait());
}

test "E2 an authored apartness premise must hold before the guest reaches its request" {
    const original = comptime program(.known, true);
    const guard = d.Block{ .signature = 0, .body = &.{
        .{ .project = .{ .value = 0, .right = false } },
        .{ .project = .{ .value = 0, .right = true } },
        .{ .same_name = .{ 1, 2 } },
        .{ .negate = 3 },
        .{ .require_true = 4 },
        .{ .close = .{ .block = 0 } },
        .{ .call = .{ 6, 0 } },
    }, .result = 7 };
    var code = original;
    code.blocks = original.blocks ++ [_]d.Block{guard};
    code.entry = original.blocks.len;
    const checked = try Checked.admit(alloc, code, .{});
    defer checked.deinit();
    const same_name = pairOf(atoms[0], atoms[0]);
    const alias = try Dialog.startNames(alloc, checked, same_name, &bindings, capacity);
    defer alias.deinit();
    try reject(error.RequirementFailed, nextEvent(alias));
    const distinct = pairOf(atoms[0], atoms[1]);
    const apart = try Dialog.startNames(alloc, checked, distinct, &bindings, capacity);
    defer apart.deinit();
    _ = try wait(apart);
}

test "E2 equal shaped requests reject crossed replies in either order" {
    const first = source.Request{
        .a = atoms[1],
        .b = atoms[1],
        .policy = .diagonal,
        .route = .deep,
        .occurrence = 11,
    };
    var second = first;
    second.occurrence = 12;
    const pairs = [_]source.Pair{
        .{ .x = atoms[2], .y = atoms[2] },
        .{ .x = atoms[2], .y = atoms[3] },
    };
    const checked = try issue(first.policy, true);
    defer checked.deinit();
    const initial = pairOf(first.a, first.b);
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 0 } }) |order| {
        const left = try Dialog.startNames(alloc, checked, initial, &bindings, capacity);
        defer left.deinit();
        const right = try Dialog.startNames(alloc, checked, initial, &bindings, capacity);
        defer right.deinit();
        const guests = [_]*Dialog{ left, right };
        const requests = [_]Dialog.Request{ try wait(left), try wait(right) };
        var trials = [_]Trial{
            try Trial.start(first, .restored),
            try Trial.start(second, .restored),
        };
        for (order) |i| {
            const trial = &trials[i];
            const other = trials[1 - i].request.occurrence;
            const pair = control.Pair{ .x = name(pairs[i].x), .y = name(pairs[i].y) };
            const before = trial.pending;
            try reject(error.WrongRequest, trial.request.reply(other, pairs[i]));
            try reject(error.WrongRequest, trial.pending.reply(other, pair));
            try same(before, trial.pending);
            const history = try trial.reply(pairs[i]);
            try equal(i == 0, history.answer.body.accepted);
            const after = trial.pending;
            const occurrence = history.request.occurrence;
            try reject(error.AlreadyAnswered, trial.pending.reply(occurrence, pair));
            try reject(error.AlreadyAnswered, trial.pending.checkpoint());
            try same(after, trial.pending);

            const guest = guests[i];
            const reply = Dialog.Reply{ .names = pairOf(pairs[i].x, pairs[i].y) };
            var fuel: usize = 1;
            try reject(error.WrongRequest, guest.respond(requests[1 - i], reply, &fuel));
            try reject(error.WrongSort, guest.reply(requests[i], true, &fuel));
            try equal(1, fuel);
            try std.testing.expect(try guest.respond(requests[i], reply, &fuel));
            try reject(error.NotWaiting, guest.respond(requests[i], reply, &fuel));
            try checkTrace(history, guest);
        }
    }
}

test "§10.2 typed interpretation and marker assertion retain their distinct operands" {
    const guest = try issue(.all, true);
    defer guest.deinit();
    const image = guest.runtime().?;
    const handler = [_]u8{ 24, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 } ++
        [_]u8{ 3, 0, 0, 0, 4, 0, 0, 0, 5, 0, 0, 0, 6, 0, 0, 0 };
    const assertion = [_]u8{ 23, 0, 4, 0, 0, 0 };
    const h = std.mem.indexOf(u8, image.bytes, &handler) orelse return error.MissingHandler;
    const a = std.mem.indexOf(u8, image.bytes, &assertion) orelse return error.MissingAssertion;
    const bytes = try alloc.dupe(u8, image.bytes);
    defer alloc.free(bytes);
    for ([_]struct { usize, u8 }{
        .{ h + 2, 2 },
        .{ h + 6, 1 },
        .{ h + 10, 3 },
        .{ h + 14, 5 },
        .{ h + 18, 5 },
        .{ h + 22, 4 },
        .{ h + 26, 5 },
        .{ a + 2, 2 },
    }) |change| {
        @memcpy(bytes, image.bytes);
        bytes[change[0]] = change[1];
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(bytes[0..16]);
        hash.update(bytes[48..]);
        var expected = image.identity;
        expected.digest = hash.finalResult();
        bytes[16..48].* = expected.digest;
        try reject(error.WrongSort, p.check.context.admit(alloc, bytes, expected, .{}));
    }
}

test "E2 checks every interpretation path before a reply can select one" {
    var guest = comptime program(.all, true);
    var interfaces = guest.signatures[0..6].*;
    guest.signatures = &interfaces;
    interfaces[1].performs = false;
    try reject(error.UndeclaredEffect, Checked.admit(alloc, guest, .{}));
    interfaces[1].performs = true;

    var blocks = guest.blocks[0..10].*;
    guest.blocks = &blocks;
    var signatures = interfaces ++ [_]d.Signature{interfaces[4]};
    guest.signatures = &signatures;
    signatures[6].output = .{ .record = 3 };
    const fields = guest.products[0..3].* ++ [_]d.Product{guest.products[1]};
    guest.products = &fields;
    for ([_]usize{ 6, 7, 8 }) |i| {
        const saved = blocks[i];
        blocks[i] = .{ .signature = 6, .body = &.{
            .{ .byte = 3 },
            .{ .pair = .{ .product = 3, .left = 1, .right = 0 } },
        }, .result = 2 };
        try reject(error.WrongSort, Checked.admit(alloc, guest, .{}));
        blocks[i] = saved;
    }
}

fn issueAndLoad(a: std.mem.Allocator) !void {
    var guest = comptime program(.all, true);
    var fields = guest.products[0..3].*;
    guest.products = &fields;
    const issuer = try Checked.issueRuntime(a, guest, .{}, .{
        .promise = "names",
        .rules = "typed",
        .observations = "all routes",
        .dependencies = "",
    }, 4096);
    defer issuer.deinit();
    fields[0].left = .name;
    try equal(.bit, issuer.product(0).?.left);
    const image = issuer.runtime().?;
    const loaded = try p.check.context.admit(a, image.bytes, image.identity, .{});
    defer loaded.deinit();
    for (guest.blocks, 0..) |block, i| try same(block, loaded.block(i).?);
    var slots: [19]d.Sort = undefined;
    try loaded.slotSorts(1, slots[0..8]);
    try same(d.Sort{ .record = 1 }, slots[7]);
    try loaded.slotSorts(2, &slots);
    try same(d.Sort{ .record = 0 }, slots[17]);
    try equal(.unit, slots[18]);
    try loaded.slotSorts(8, slots[0..9]);
    try equal(.unit, slots[5]);
}

test "E2 typed handlers retain their slots through issuance and allocation failures" {
    try std.testing.checkAllAllocationFailures(alloc, issueAndLoad, .{});
}

test "E2 the local handler cannot grant its callbacks a missing effect" {
    var guest = comptime program(.all, true);
    var signatures = guest.signatures[0..6].* ++ [_]d.Signature{guest.signatures[3]};
    guest.signatures = &signatures;
    signatures[1].performs = false;
    signatures[2].performs = false;
    var blocks = guest.blocks[0..10].*;
    var ops = blocks[2].body[0..18].*;
    ops[14] = .{ .copy = 14 };
    blocks[2].body = &ops;
    guest.blocks = &blocks;
    const valid = try Checked.admit(alloc, guest, .{});
    defer valid.deinit();
    for ([_]usize{ 4, 5, 6, 7, 8 }) |i| {
        const saved = blocks[i].signature;
        signatures[6] = signatures[saved];
        signatures[6].performs = true;
        blocks[i].signature = 6;
        try reject(error.UndeclaredEffect, Checked.admit(alloc, guest, .{}));
        blocks[i].signature = saved;
    }
    signatures[6] = .{ .input = .bit, .output = .byte };
    blocks[5] = .{ .signature = 6, .body = &.{.{ .byte = 9 }}, .result = 1 };
    try reject(error.WrongSort, Checked.admit(alloc, guest, .{}));
}

test "E2 conventional fork selects an unset route once and rejects mismatches" {
    var scope: control.Scope = .{};
    const left = try scope.bind('a', name(atoms[0]));
    const right = try scope.bind('b', name(atoms[1]));
    var open = try (control.Request{
        .scope = scope,
        .capture = .{ .slots = .{ left, right } },
        .policy = .known,
        .occurrence = 37,
    }).wait();
    const pair = control.Pair{ .x = name(atoms[0]), .y = name(atoms[1]) };
    try reject(error.MissingRoute, open.reply(37, pair));
    var chosen = try open.fork(.bare);
    try reject(error.WrongRoute, chosen.fork(.deep));
    var same_route = try chosen.fork(.bare);
    const result = try same_route.reply(37, pair);
    try equal(@as(u8, 3), result.performed.block);
    try equal(true, result.performed.payload);
    try reject(error.AlreadyAnswered, same_route.fork(.bare));
}
