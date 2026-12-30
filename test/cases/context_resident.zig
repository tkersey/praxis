const std = @import("std");
const p = @import("praxis");
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const host = p.host.context;
const equal = std.testing.expectEqual;
const reject = std.testing.expectError;
const expect = std.testing.expect;
const alloc = std.testing.allocator;

fn checkUse(open: host.Started, reissue: bool) !host.Receipt {
    const session = open.session;
    const handle = open.handle;
    const old = open.receipt;
    try reject(error.Finished, session.reobserve(handle, old, 1));
    const after = if (reissue) try session.reobserve(handle, old, 0) else old;
    try equal(old.terminal.bytes(), after.terminal.bytes());
    try equal(old.issuer, after.issuer);
    try equal(@as(u64, @intFromBool(reissue)), after.generation);
    if (reissue) {
        try reject(error.StaleReceipt, session.reobserve(handle, old, 0));
        try reject(error.StaleReceipt, session.observe(handle, old));
    } else {
        try equal(old.terminal, try session.observe(handle, old));
    }
    var forged = after;
    forged.terminal.answer = !forged.terminal.answer;
    try reject(error.StaleReceipt, session.observe(handle, forged));
    forged = after;
    forged.terminal.program.binding[0] ^= 1;
    try reject(error.StaleReceipt, session.observe(handle, forged));
    forged = after;
    forged.terminal.program.digest[0] ^= 1;
    try reject(error.StaleReceipt, session.observe(handle, forged));
    try equal(old.terminal, try session.observe(handle, after));
    const latest = try session.reobserve(handle, after, 0);
    try equal(after.generation + 1, latest.generation);
    try equal(old.terminal, try session.observe(handle, latest));
    return latest;
}

test "E2 a terminal answer survives renewal but the old receipt does not" {
    const program = try Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{}, .{ .promise = "bit", .observations = "answer", .rules = "", .dependencies = "" }, 4096);
    defer program.deinit();
    var a: host.Resident = .{};
    var b: host.Resident = .{};
    var before: ?struct { open: host.Started, latest: host.Receipt } = null;
    for ([_]bool{ false, true }) |answer| {
        const dialog = try Dialog.start(alloc, program, answer, &.{}, .{});
        defer dialog.deinit();
        try reject(error.Unfinished, dialog.terminal());
        try reject(error.Unfinished, a.openTerminal(dialog));
        if (before) |prior| {
            try equal(
                prior.latest.terminal,
                try prior.open.session.observe(prior.open.handle, prior.latest),
            );
        }
        var fuel: usize = 1;
        try equal(Dialog.Progress{ .returned = answer }, try dialog.pump(&fuel));
        try equal(0, fuel);
        const first = try a.openTerminal(dialog);
        const second = try b.openTerminal(dialog);
        if (before) |prior| {
            try reject(
                error.NotOwner,
                first.session.observe(prior.open.handle, prior.latest),
            );
        }
        try equal(answer, first.receipt.terminal.answer);
        try equal(first.receipt.terminal.bytes(), second.receipt.terminal.bytes());
        try expect(first.receipt.issuer != second.receipt.issuer);
        try reject(error.NotOwner, first.session.observe(second.handle, first.receipt));
        try reject(error.StaleReceipt, first.session.observe(first.handle, second.receipt));
        const t0 = try checkUse(first, false);
        const t1 = try checkUse(second, true);
        try equal(t0.terminal.bytes(), t1.terminal.bytes());
        try expect(t0.generation != t1.generation);
        before = .{ .open = first, .latest = t0 };
    }
}

test "E2 terminal resident requires an issued runtime image" {
    const admitted = try Checked.admit(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{});
    defer admitted.deinit();
    const dialog = try Dialog.start(alloc, admitted, true, &.{}, .{});
    defer dialog.deinit();
    try reject(error.Unfinished, dialog.terminal());
    var fuel: usize = 1;
    try equal(Dialog.Progress{ .returned = true }, try dialog.pump(&fuel));
    try reject(error.NoRuntime, dialog.terminal());
    var resident: host.Resident = .{};
    try reject(error.NoRuntime, resident.openTerminal(dialog));
}

test "E2 nested child dialogs cannot mint root terminals or resident receipts" {
    const program = try Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .nested = 1 } },
                .{ .negate = 1 },
            }, .result = 2 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{}, .{
        .promise = "nested",
        .observations = "root",
        .rules = "",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    const names = [_]Dialog.Name{@splat('n')};
    const parent = try Dialog.start(alloc, program, true, &names, .{});
    defer parent.deinit();
    var fuel: usize = 8;
    const req = (try parent.pump(&fuel)).request;
    const child = try parent.beginNested(req, alloc, .{});
    defer child.deinit();
    var resident: host.Resident = .{};
    try reject(error.ParentRequired, child.terminal());
    try reject(error.ParentRequired, resident.openTerminal(child));
    try equal(Dialog.Progress{ .returned = true }, try child.pump(&fuel));
    try reject(error.ParentRequired, child.terminal());
    try reject(error.ParentRequired, resident.openTerminal(child));
    try expect(try parent.join(req, child, &fuel));
    try equal(Dialog.Progress{ .returned = false }, try parent.pump(&fuel));
    const opened = try resident.openTerminal(parent);
    try equal(false, (try opened.session.observe(opened.handle, opened.receipt)).answer);
}

test "E2 inspecting a token separates every renewal of one terminal" {
    const program = try Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit }},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    }, .{}, .{ .promise = "bit", .observations = "answer", .rules = "", .dependencies = "" }, 4096);
    defer program.deinit();
    const dialog = try Dialog.start(alloc, program, true, &.{}, .{});
    defer dialog.deinit();
    var fuel: usize = 1;
    try equal(Dialog.Progress{ .returned = true }, try dialog.pump(&fuel));
    const answers = try terminalClasses(dialog, .answer);
    const tokens = try terminalClasses(dialog, .answer_and_token);
    try equal(1, answers);
    try equal(32, tokens);
    try equal(0, std.math.log2_int_ceil(usize, answers));
    try equal(5, std.math.log2_int_ceil(usize, tokens));
}

const OwnerPromise = enum { answer, answer_and_token };

fn terminalClasses(dialog: *Dialog, comptime promise: OwnerPromise) !usize {
    const cut = try dialog.terminal();
    var resident: host.Resident = .{};
    const start = try resident.openTerminal(dialog);
    const owner = start.session;
    const h = start.handle;
    const Observation = switch (promise) {
        .answer => bool,
        .answer_and_token => struct {
            answer: bool,
            issuer: @TypeOf(start.receipt.issuer),
            generation: @TypeOf(start.receipt.generation),
        },
    };
    var history: [32]host.Receipt = undefined;
    var seen: [history.len]Observation = undefined;
    var classes: usize = 0;
    for (&history, 0..) |*current, i| {
        current.* = if (i == 0) start.receipt else try owner.reobserve(h, history[i - 1], 0);
        const terminal = try owner.observe(h, current.*);
        try equal(cut.bytes(), terminal.bytes());
        try equal(cut, current.terminal);
        try equal(start.receipt.issuer, current.issuer);
        try equal(i, current.generation);
        const observation: Observation = switch (promise) {
            .answer => terminal.answer,
            .answer_and_token => .{
                .answer = terminal.answer,
                .issuer = current.issuer,
                .generation = current.generation,
            },
        };
        for (seen[0..classes]) |prior| {
            if (std.meta.eql(prior, observation)) break;
        } else {
            seen[classes] = observation;
            classes += 1;
        }
        // Each prior receipt succeeded at its own cut and separates it from this one.
        for (history[0..i]) |previous| {
            try reject(error.StaleReceipt, owner.observe(h, previous));
        }
        try equal(terminal, try owner.observe(h, current.*));
        try equal(terminal, try dialog.terminal());
    }
    // With the issuer fixed, both promises still require these owner distinctions.
    const owner_bits = std.math.log2_int_ceil(usize, history.len);
    const generation_bits = @bitSizeOf(@TypeOf(start.receipt.generation));
    try equal(5, owner_bits);
    try expect(generation_bits >= owner_bits);
    try equal(64, generation_bits);
    try equal(128, generation_bits + @bitSizeOf(@TypeOf(start.receipt.issuer)));
    return classes;
}
