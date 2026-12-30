const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const Trial = Dialog.Trial;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;

const input: Dialog.Names = .{ .x = @fromBackingInt(0x1234000000000007), .y = @fromBackingInt(7) };
const names = [_]Dialog.Name{@splat('C')};

const factory = d.Block{ .signature = 1, .body = &.{
    .{ .project = .{ .value = 0, .right = false } },
    .{ .project = .{ .value = 0, .right = true } },
    .{ .pair = .{ .product = 0, .left = 2, .right = 1 } },
    .{ .pair = .{ .product = 0, .left = 1, .right = 2 } },
    .{ .pair = .{ .product = 1, .left = 4, .right = 1 } },
    .{ .pair = .{ .product = 1, .left = 4, .right = 2 } },
    .{ .pair = .{ .product = 2, .left = 5, .right = 6 } },
}, .result = 7 };

const root = d.Block{ .signature = 0, .body = &.{
    .{ .close = .{ .block = 1 } },
    .{ .call = .{ 1, 0 } },
    .{ .literal = true },
    .{ .request = .{ .site = 0, .payload = 3, .repeatable = true } },
    .{ .observe = 2 },
    .{ .project = .{ .value = 2, .right = false } },
    .{ .project = .{ .value = 6, .right = false } },
    .{ .project = .{ .value = 7, .right = false } },
    .{ .project = .{ .value = 2, .right = true } },
    .{ .project = .{ .value = 9, .right = true } },
    .{ .pick_name = .{ .condition = 4, .yes = 10, .no = 8 } },
    .{ .same_name = .{ 11, 8 } },
}, .result = 12 };

const source: d.Program = .{
    .products = &.{
        .{ .left = .name, .right = .name },
        .{ .left = .{ .record = 0 }, .right = .name },
        .{ .left = .{ .record = 1 }, .right = .{ .record = 1 } },
    },
    .signatures = &.{
        .{ .input = .names, .output = .bit, .requests = true },
        .{ .input = .names, .output = .{ .record = 2 } },
    },
    .blocks = &.{ root, factory },
    .replies = &.{.bit},
};

const exact: p.run.context.Capacity = .{
    .frames = 1,
    .values = root.first() + root.body.len,
    .closures = 1,
    .cells = 0,
    .records = 7,
};

fn capture(guest: *Dialog) !*const Trial {
    var fuel: usize = 32;
    const stop = (try guest.pumpObserved(&fuel)).request;
    try equal(names[0], stop.name);
    try expect(stop.payload);
    fuel = 0;
    try equal(null, try guest.captureStep(stop, &fuel));
    try equal(stop, (try guest.pumpObserved(&fuel)).request);
    for (0..80) |_| {
        fuel = 1;
        const trial = try guest.captureStep(stop, &fuel);
        try equal(0, fuel);
        if (trial) |done| return done;
    }
    return error.CaptureStalled;
}

fn checkGraph(branch: *Dialog) !*const Dialog.Record {
    var fuel: usize = 64;
    const parent = (try branch.pumpObserved(&fuel)).observed.record;
    try equal(2, parent.product());
    const left = parent.left().record;
    const right = parent.right().record;
    try expect(left != right);
    try equal(1, left.product());
    try equal(1, right.product());
    try equal(input.x, left.right().name);
    try equal(input.y, right.right().name);
    const shared = left.left().record;
    try equal(shared, right.left().record);
    try equal(0, shared.product());
    try equal(input.x, shared.left().name);
    try equal(input.y, shared.right().name);
    return shared;
}

fn checkAnswer(branch: *Dialog, answer: bool) !void {
    var fuel: usize = 8;
    try equal(!answer, (try branch.pumpObserved(&fuel)).returned);
    try equal(0, fuel);
}

test "E2 capture drops a dead product and preserves a shared descendant after return" {
    const program = try Checked.issueRuntime(alloc, source, .{}, .{
        .promise = "shared names",
        .rules = "literal",
        .observations = "graph, selected name equality",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    var initial = exact;
    initial.frames += 1;
    initial.values += factory.first() + factory.body.len;
    initial.records += 1;
    const guest = try Dialog.startNames(alloc, program, input, &names, initial);
    defer guest.deinit();
    const warm = try capture(guest);
    var once = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const cut = try warm.checkpoint(once.allocator(), 4096);
    defer cut.deinit();
    try equal(cut.bytes.len, once.allocated_bytes);
    var short = exact;
    short.records -= 1;
    try fails(error.TooLarge, Trial.restore(alloc, program, cut.bytes, cut.point, .{
        .capacity = short,
    }));
    const cold = try Trial.restore(alloc, program, cut.bytes, cut.point, .{ .capacity = exact });
    defer cold.deinit();

    for ([_]*const Trial{ warm, cold.trial() }) |trial| {
        try fails(error.NoSpace, trial.fork(alloc, true, short));
        const a = try trial.fork(alloc, false, exact);
        defer a.deinit();
        const b = try trial.fork(alloc, true, exact);
        defer b.deinit();
        const first = try checkGraph(a);
        const second = try checkGraph(b);
        try expect(first != second);
        try checkAnswer(b, true);
        try checkAnswer(a, false);
        const copy = try trial.checkpoint(alloc, cut.bytes.len);
        defer copy.deinit();
        try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);
    }
}

fn checkObservedRecord(rec: *const Dialog.Record, first: Dialog.Atom, second: Dialog.Atom) !void {
    try equal(@as(usize, 0), rec.product());
    try equal(Dialog.Observation{ .name = first }, rec.left());
    try equal(Dialog.Observation{ .name = second }, rec.right());
}

fn issueObserveProgram() !*const Checked {
    const observe_factory = d.Block{ .signature = 1, .body = &.{
        .{ .project = .{ .value = 0, .right = false } },
        .{ .project = .{ .value = 0, .right = true } },
        .{ .pair = .{ .product = 0, .left = 2, .right = 1 } },
        .{ .observe = 3 },
        .{ .pair = .{ .product = 0, .left = 1, .right = 2 } },
        .{ .observe = 5 },
    }, .result = 5 };
    const observe_root = d.Block{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .call = .{ 1, 0 } },
        .{ .literal = true },
        .{ .request = .{ .site = 0, .payload = 3, .repeatable = true } },
        .{ .observe = 2 },
    }, .result = 4 };
    return Checked.issueRuntime(alloc, .{
        .products = &.{.{ .left = .name, .right = .name }},
        .signatures = &.{
            .{ .input = .names, .output = .bit, .requests = true },
            .{ .input = .names, .output = .{ .record = 0 } },
        },
        .blocks = &.{ observe_root, observe_factory },
        .replies = &.{.bit},
    }, .{}, .{
        .promise = "observed records stay valid",
        .rules = "literal",
        .observations = "pre-capture dead and live records",
        .dependencies = "",
    }, 4096);
}

test "E2 observed records remain valid and immutable across captureStep and capture" {
    const prog = try issueObserveProgram();
    defer prog.deinit();
    const guest = try Dialog.startNames(alloc, prog, input, &names, .{
        .frames = 2,
        .values = 16,
        .closures = 1,
        .cells = 0,
        .records = 5,
    });
    defer guest.deinit();
    var fuel: usize = 32;
    const dead_rec = (try guest.pumpObserved(&fuel)).observed.record;
    const live_rec = (try guest.pumpObserved(&fuel)).observed.record;
    const stop = (try guest.pumpObserved(&fuel)).request;
    try checkObservedRecord(dead_rec, input.y, input.x);
    try checkObservedRecord(live_rec, input.x, input.y);

    var done: ?*const Trial = null;
    for (0..64) |_| {
        fuel = 1;
        done = try guest.captureStep(stop, &fuel);
        try checkObservedRecord(dead_rec, input.y, input.x);
        try checkObservedRecord(live_rec, input.x, input.y);
        if (done != null) break;
    }
    const warm = done orelse return error.CaptureStalled;
    const cut = try warm.checkpoint(alloc, 4096);
    defer cut.deinit();
    try checkObservedRecord(dead_rec, input.y, input.x);
    try checkObservedRecord(live_rec, input.x, input.y);
    const branch = try warm.fork(alloc, true, .{
        .frames = 1,
        .values = 6,
        .closures = 1,
        .cells = 0,
        .records = 4,
    });
    defer branch.deinit();
    fuel = 16;
    const post_rec = (try branch.pumpObserved(&fuel)).observed.record;
    try checkObservedRecord(post_rec, input.x, input.y);
    try expect(post_rec != live_rec);
    try checkObservedRecord(dead_rec, input.y, input.x);
    try checkObservedRecord(live_rec, input.x, input.y);
}

test "E2 default Capacity and Trial.Limits run, decodeInert, restore, and fork" {
    const program = try Checked.issueRuntime(alloc, source, .{}, .{
        .promise = "default E2 capacities",
        .rules = "literal",
        .observations = "graph, selected name equality",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    const guest = try Dialog.startNames(alloc, program, input, &names, .{});
    defer guest.deinit();
    const warm = try capture(guest);
    const cut = try warm.checkpoint(alloc, 4096);
    defer cut.deinit();
    try Trial.decodeInert(alloc, program, cut.bytes, .{});
    const cold = try Trial.restore(alloc, program, cut.bytes, cut.point, .{});
    defer cold.deinit();
    for ([_]*const Trial{ warm, cold.trial() }) |trial| {
        const branch = try trial.fork(alloc, true, .{});
        defer branch.deinit();
        _ = try checkGraph(branch);
        try checkAnswer(branch, true);
    }
}
