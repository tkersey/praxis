const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const Trial = Dialog.Trial;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

const names = [_]Dialog.Name{ @splat('s'), @splat('i'), @splat('p') };
const capacity = p.run.context.Capacity{
    .frames = 32,
    .values = 256,
    .cells = 5,
    .closures = 64,
    .records = 64,
    .limbs = 32,
};
const callback = d.Sort{ .function = 0 };
const no = d.Op{ .literal = false };
const portal = d.Op{ .request = .{ .site = 1, .payload = 0, .repeatable = true } };
const park = d.Op{ .request = .{ .site = 2, .payload = 0, .repeatable = true } };

fn close(block: usize, slot: usize) d.Op {
    return .{ .close = .{ .block = block, .capture = slot } };
}

fn call(f: usize, x: usize) d.Op {
    return .{ .call = .{ f, x } };
}

fn client(body: []const d.Op) d.Block {
    return .{ .signature = 0, .capture = .natural_cell, .body = body, .result = 0 };
}

const up = 1;
const down = 2;
const visit = 3;
const when_odd = 4;
const again = 5;
const toggle = 6;
const observe = 7;
const up_if = 8;
const inside = 9;
const inner = 10;
const first = 11;
const setup = 14;

const service = [_]d.Block{
    .{ .signature = 0, .body = &.{
        .zero, .{ .fresh = 1 }, close(setup + 22, 2), call(3, 0),
    }, .result = 4 },
    .{ .signature = 0, .capture = .natural_cell, .body = &.{
        .{ .read = 1 }, .{ .increment = 2 }, .{ .write = .{ 1, 3 } }, no,
    }, .result = 5 },
    .{
        .signature = 1,
        .capture = .natural_cell,
        .body = &.{
            .{ .read = 1 },
            .{ .is_zero = 2 },
            .{ .pred0 = 2 },
            .{ .write = .{ 1, 4 } },
            no,
            call(0, 6),
        },
        .result = 6,
        .branch = .{ .when = 3, .target = up },
    },
    .{ .signature = 1, .capture = .natural_cell, .body = &.{
        no, call(0, 2), .{ .read = 1 }, .{ .odd = 4 }, close(when_odd, 0), call(6, 5),
    }, .result = 2 },
    .{
        .signature = 0,
        .capture = callback,
        .body = &.{no},
        .result = 2,
        .branch = .{ .when = 0, .target = again },
    },
    .{ .signature = 0, .capture = callback, .body = &.{call(1, 0)}, .result = 0 },
    .{ .signature = 0, .capture = .cell, .body = &.{
        .{ .read = 1 }, .{ .negate = 2 }, .{ .write = .{ 1, 3 } },
    }, .result = 3 },
    client(&.{
        no,
        .{ .fresh = 2 },
        close(toggle, 3),
        close(visit, 1),
        call(5, 4),
        .{ .read = 3 },
        .{ .pair = .{ .product = 0, .left = 2, .right = 7 } },
        .{ .observe = 8 },
    }),
    .{
        .signature = 0,
        .capture = .natural_cell,
        .body = &.{no},
        .result = 2,
        .branch = .{ .when = 0, .target = up },
    },
    client(&.{ close(up, 1), call(2, 0), close(observe, 1), call(4, 0), park }),
};

const Script = enum { replay, separate };

fn terms(comptime script: Script) [setup + 24]d.Block {
    const clients = switch (script) {
        .replay => [_]d.Block{
            client(&.{ portal, close(inside, 1), close(down, 1), call(4, 3) }),
            client(&.{ close(observe, 1), call(2, 0), close(up, 1), call(4, 0) }),
            service[observe],
            service[observe],
        },
        .separate => [_]d.Block{
            client(&.{portal}),
            client(&.{}),
            client(&.{
                close(first, 1), close(down, 1), call(3, 2), close(observe, 1), call(3, 5),
            }),
            client(&.{}),
        },
    };
    var blocks = service ++ clients ++ @as([24]d.Block, undefined);
    for (1..13) |i| {
        const start = setup + 2 * (i - 1);
        const next = if (i == 1) inner else start - 2;
        blocks[start] = client(&.{
            .{ .request = .{ .site = 0, .payload = 0 } },
            close(up_if, 1),
            call(3, 2),
            .{ .literal = true },
        });
        blocks[start].branch = .{ .when = 5, .target = start + 1 };
        const enter = [_]d.Op{ close(next, 1), close(down, 1), call(3, 2) };
        const boundary = [_]d.Op{ close(first + (i - 1) / 4, 1), call(5, 4) };
        var invoke = client(if (i % 4 == 0) &(enter ++ boundary) else &enter);
        invoke.result = invoke.body.len + 1;
        blocks[start + 1] = invoke;
    }
    return blocks;
}

fn issue(a: std.mem.Allocator, comptime script: Script) !*const Checked {
    const blocks = comptime terms(script);
    return checked(a, &blocks, @tagName(script));
}

fn checked(a: std.mem.Allocator, blocks: []const d.Block, rules: []const u8) !*const Checked {
    return withSignatures(a, blocks, rules, &signatures);
}

const signatures = [_]d.Signature{
    .{ .input = .bit, .output = .bit, .requests = true },
    .{ .input = callback, .output = .bit, .requests = true },
};

fn withSignatures(
    a: std.mem.Allocator,
    blocks: []const d.Block,
    rules: []const u8,
    types: []const d.Signature,
) !*const Checked {
    return Checked.issueRuntime(a, .{
        .signatures = types,
        .products = &.{.{ .left = .bit, .right = .bit }},
        .operations = names.len,
        .blocks = blocks,
    }, .{}, .{
        .promise = "open pending calls",
        .rules = rules,
        .observations = "fresh toggles",
        .dependencies = "",
    }, 8192);
}

fn request(guest: *Dialog, site: usize, fuel: *usize) !Dialog.Request {
    const q = (try guest.pumpObserved(fuel)).request;
    try equal(names[site], q.name);
    try equal(false, q.payload);
    return q;
}

fn capture(guest: *Dialog, flags: u12) !*const Trial {
    return install(guest, flags, 12);
}

fn install(guest: *Dialog, flags: u12, count: usize) !*const Trial {
    var fuel: usize = 2048;
    for (0..count) |i| {
        const q = try request(guest, 0, &fuel);
        const increment = flags >> @intCast(count - 1 - i) & 1 == 0;
        try expect(try guest.reply(q, increment, &fuel));
    }
    const inner_request = try request(guest, 1, &fuel);
    const trial = try guest.capture(inner_request);
    try equal(inner_request.occurrence, trial.subject().?);
    return trial;
}

fn checkToggle(branch: *Dialog, fuel: *usize, bit: bool) !void {
    const row = (try branch.pumpObserved(fuel)).observed.record;
    try equal(false, row.left().bit);
    try equal(bit, row.right().bit);
}

fn observeInside(branch: *Dialog, fuel: *usize) !Dialog.Request {
    try checkToggle(branch, fuel, false);
    return request(branch, 2, fuel);
}

fn finish(guest: *Dialog, expected: []const bool, fuel: *usize) !void {
    for (expected) |bit| try checkToggle(guest, fuel, bit);
    try equal(Dialog.Event{ .returned = false }, try guest.pumpObserved(fuel));
}

fn play(trial: *const Trial, script: Script, expected: []const bool) !void {
    const branch = try trial.fork(alloc, false, capacity);
    defer branch.deinit();
    var fuel: usize = 2048;
    if (script == .replay) {
        const q = try observeInside(branch, &fuel);
        try expect(try branch.reply(q, false, &fuel));
    }
    try finish(branch, expected, &fuel);
}

const compiler = p.compiler.context;
const windows = [_]compiler.Window{
    .{ .client = inner },
    .{ .client = first },
    .{ .client = first + 1 },
    .{ .client = first + 2 },
};

fn checkHistory(program: *const Checked, flags: u12, map: *const compiler.ReturnMap) !void {
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, flags);
    var limits = p.data.DerivationLimits{};
    const path = try trial.returnPath(&limits);
    try equal(flags, path.conditions);
    var compact = try map.select(trial, &limits);
    try equal(map.machine.entries[flags], compact.state);
    try equal(null, try compact.step(.down));
    try equal(null, try compact.step(.up));
    try equal(1, (try compact.step(.read)).?);
    try equal(null, try compact.step(.ret));
    var expected: [3]bool = undefined;
    var n: usize = 2;
    for (&expected, 0..) |*bit, i| {
        const block: u4 = @truncate(flags >> @intCast(4 * i));
        n += @popCount(block);
        bit.* = n % 2 == 0;
        try equal(null, try compact.step(.ret));
        try equal(bit.*, (try compact.step(.read)).? == 0);
        if (i == 0) {
            n += 1;
            try equal(null, try compact.step(.up));
        }
    }
    try std.testing.expectError(error.Refused, compact.step(.ret));
    try play(trial, .replay, &expected);
}

test "§9.1 all twelve-flag histories run the bounded client through three return blocks" {
    const program = try issue(alloc, .replay);
    defer program.deinit();
    var limits = p.data.DerivationLimits{};
    var map = blk: {
        const guest = try Dialog.start(alloc, program, false, &names, capacity);
        defer guest.deinit();
        const trial = try capture(guest, 0x301);
        break :blk try compiler.compileReturns(alloc, trial, 1, &windows, &limits);
    };
    defer map.deinit(alloc);
    try equal(146, map.machine.cells.len);
    for (0..4096) |word| {
        errdefer std.debug.print("flags={x}\n", .{word});
        try checkHistory(program, @intCast(word), &map);
    }
}

fn parked(program: *const Checked, trial: *const Trial, expected: []const bool) !void {
    const cut = blk: {
        const branch = try trial.fork(alloc, false, capacity);
        defer branch.deinit();
        var fuel: usize = 2048;
        const waiting = try branch.capture(try observeInside(branch, &fuel));
        const warm = try waiting.fork(alloc, false, capacity);
        defer warm.deinit();
        try finish(warm, expected, &fuel);
        break :blk try waiting.checkpoint(alloc, 8192);
    };
    defer cut.deinit();
    const restored = try Trial.restore(alloc, program, cut.bytes, cut.point, .{
        .capacity = capacity,
    });
    defer restored.deinit();
    const branch = try restored.trial().fork(alloc, false, capacity);
    defer branch.deinit();
    var fuel: usize = 2048;
    try finish(branch, expected, &fuel);
}

fn roundTrip(comptime script: Script, flags: u12, expected: []const bool) !void {
    const program = try issue(alloc, script);
    defer program.deinit();
    const cut = blk: {
        const guest = try Dialog.start(alloc, program, false, &names, capacity);
        defer guest.deinit();
        const trial = try capture(guest, flags);
        try play(trial, script, expected);
        break :blk try trial.checkpoint(alloc, 8192);
    };
    defer cut.deinit();
    const image = program.runtime().?;
    const admitted = try p.check.context.admit(alloc, image.bytes, image.identity, .{});
    defer admitted.deinit();
    const restored = try Trial.restore(alloc, admitted, cut.bytes, cut.point, .{
        .capacity = capacity,
    });
    defer restored.deinit();
    var limits = p.data.DerivationLimits{};
    const h: u8 = if (script == .replay) 1 else 2;
    var map = try compiler.compileReturns(alloc, restored.trial(), h, &windows, &limits);
    defer map.deinit(alloc);
    const state = try map.select(restored.trial(), &limits);
    try equal(map.machine.entries[flags], state.state);
    if (script == .replay) {
        try parked(admitted, restored.trial(), expected);
    } else try play(restored.trial(), script, expected);
}

test "§9.5 literal trials resume at the inner cut and just before compensation" {
    for ([_]u12{ 0x001, 0x031, 0x301 }) |flags| {
        try roundTrip(.replay, flags, &.{ false, true, true });
        try roundTrip(.separate, flags, &.{flags != 0x031});
    }
}

const c = p.data.context.periodic;
const histories = [_]u12{ 0x001, 0x031, 0x301 };

fn project(
    a: std.mem.Allocator,
    program: *const Checked,
    budget: u8,
    selected: *[3]u32,
) !compiler.ReturnMap {
    var limits = p.data.DerivationLimits{};
    var map = blk: {
        const guest = try Dialog.start(a, program, false, &names, capacity);
        defer guest.deinit();
        const trial = try capture(guest, histories[0]);
        break :blk try compiler.compileReturns(a, trial, budget, &windows, &limits);
    };
    errdefer map.deinit(a);
    for (histories, selected) |flags, *state| {
        const guest = try Dialog.start(a, program, false, &names, capacity);
        defer guest.deinit();
        const trial = try capture(guest, flags);
        state.* = (try map.select(trial, &limits)).state;
    }
    return map;
}

fn separate(a: std.mem.Allocator) !void {
    const program = try issue(a, .separate);
    defer program.deinit();
    var ids: [3]u32 = undefined;
    var stronger = try project(a, program, 2, &ids);
    defer stronger.deinit(a);
    const moves = [_]c.Step{ .ret, .ret, .down, .ret, .down };
    for (ids, [_]u8{ 0, 1, 0 }) |id, parity| {
        var run = p.run.context.Periodic{ .cells = stronger.machine.cells, .state = id };
        for (moves) |move| try equal(null, try run.step(move));
        try equal(parity, (try run.step(.read)).?);
    }
}

fn edge(id: u32) !u8 {
    if (id == c.none) return 255;
    if (id >= 146) return error.InvalidEdge;
    return @intCast(id);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    try separate(init.gpa);
    const program = try issue(init.gpa, .replay);
    defer program.deinit();
    var ids: [3]u32 = undefined;
    var map = try project(init.gpa, program, 1, &ids);
    defer map.deinit(init.gpa);
    try equal(146, map.machine.cells.len);
    const selected = ids[0];
    for (ids) |id| try equal(selected, id);

    const script = [_]c.Step{
        .down, .up, .read, .ret, .ret, .read, .up, .ret, .read, .ret, .read,
    };
    var bytes: [1 + script.len + 146 * 7]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try out.writeByte(try edge(selected));
    for (script) |move| try out.writeByte(@backingInt(move));
    for (map.machine.cells) |cell| {
        const s = cell.sort;
        try out.writeAll(&.{ s.site, s.remaining, s.depth, cell.read });
        try out.writeAll(&.{ try edge(cell.up), try edge(cell.down), try edge(cell.ret) });
    }
    try equal(bytes.len, out.end);
    var output = try std.Io.Dir.cwd().createFileAtomic(init.io, args[1], .{ .replace = true });
    defer output.deinit(init.io);
    try output.file.writeStreamingAll(init.io, &bytes);
    try output.replace(init.io);
}

const Layout = struct {
    rights: [6]compiler.Window = undefined,
    widths: [5]u8 = undefined,
    len: usize = 0,

    fn generate(self: *Layout, code: usize) !*const Checked {
        var blocks = comptime terms(.replay);
        blocks[0].body = &.{ .zero, .{ .fresh = 1 }, close(setup + 8, 2), call(3, 0) };
        blocks[inner] = client(&.{portal});
        blocks[first] = service[observe];
        const mutate = comptime [_]d.Op{ close(up, 1), call(2, 0), close(observe, 1), call(4, 0) };
        blocks[first + 1] = client(&mutate);
        self.rights[0] = .{ .client = inner };
        var bodies: [5][5]d.Op = undefined;
        var last: usize = 0;
        var digits = code;
        for (&bodies, 1..) |*ops, i| {
            const id = setup + 2 * (i - 1);
            const next = if (i == 1) inner else id - 2;
            const action = if (i == 5) digits + 1 else digits % 3;
            digits /= 3;
            const target: usize = if (action == 2) first + 1 else first;
            ops.* = .{ close(next, 1), close(down, 1), call(3, 2), close(target, 1), call(5, 4) };
            const len: usize = if (action == 0) 3 else 5;
            blocks[id + 1] = client(ops[0..len]);
            blocks[id + 1].result = 1 + len;
            if (action == 0) continue;
            self.widths[self.len] = @intCast(i - last);
            last = i;
            self.len += 1;
            self.rights[self.len] = .{ .client = target };
        }
        return checked(alloc, blocks[0 .. setup + 10], "generated return behavior");
    }

    fn replay(self: Layout, trial: *const Trial, map: *const compiler.ReturnMap) !u32 {
        var limits = p.data.DerivationLimits{};
        var reduced = try map.select(trial, &limits);
        const start = reduced.state;
        var resources = capacity;
        resources.cells = 1 + self.len;
        const branch = try trial.fork(alloc, false, resources);
        defer branch.deinit();
        var fuel: usize = 2048;
        for (self.rights[1 .. self.len + 1]) |w| {
            try equal(null, try reduced.step(.ret));
            if (w.client == first + 1) try equal(null, try reduced.step(.up));
            try checkToggle(branch, &fuel, (try reduced.step(.read)).? == 0);
        }
        try finish(branch, &.{}, &fuel);
        return start;
    }

    fn compare(self: Layout, program: *const Checked, budget: u8) !void {
        const oracle = @import("oracle").periodic;
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const reference = try oracle.interpret(arena.allocator(), .{
            .blocks = self.widths[0..self.len],
            .initial = budget,
            .allowed = 0x3f,
            .actions = .{ .stay, .inc },
            .word = &.{ 0, 1 },
        });
        var ids: [32]u32 = undefined;
        var limits = p.data.DerivationLimits{};
        const rights = self.rights[0 .. self.len + 1];
        var map: ?compiler.ReturnMap = null;
        defer if (map) |*m| m.deinit(alloc);
        for (reference.entries, 0..) |id, i| {
            const guest = try Dialog.start(alloc, program, false, &names, capacity);
            defer guest.deinit();
            const trial = try install(guest, @intCast(i), 5);
            if (map == null) {
                map = try compiler.compileReturns(alloc, trial, budget, rights, &limits);
            }
            ids[i] = try self.replay(trial, &map.?);
            for (ids[0..i], reference.entries[0..i]) |actual, expected| {
                try equal(id == expected, ids[i] == actual);
            }
        }
        try equal(reference.rows.len, map.?.machine.cells.len);
    }
};

test "§9.6 recover boundaries from 162 generated guest bodies under two contracts each" {
    for (0..162) |code| {
        errdefer std.debug.print("layout={}\n", .{code});
        var layout = Layout{};
        const program = try layout.generate(code);
        defer program.deinit();
        try layout.compare(program, 1);
        try layout.compare(program, 2);
    }
}

test "§9.6 a frozen map rejects a different program and a different client sequence" {
    const program = try issue(alloc, .replay);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0x031);
    var limits = p.data.DerivationLimits{};
    var swapped = windows;
    std.mem.swap(compiler.Window, &swapped[1], &swapped[2]);
    try fails(error.DifferentPath, compiler.compileReturns(alloc, trial, 1, &swapped, &limits));
    const fewer = windows[0..3];
    try fails(error.DifferentPath, compiler.compileReturns(alloc, trial, 1, fewer, &limits));
    var map = try compiler.compileReturns(alloc, trial, 1, &windows, &limits);
    defer map.deinit(alloc);
    const other = try issue(alloc, .separate);
    defer other.deinit();
    const foreign = try Dialog.start(alloc, other, false, &names, capacity);
    defer foreign.deinit();
    try fails(error.DifferentPath, map.select(try capture(foreign, 0x031), &limits));
    const twin = try issue(alloc, .replay);
    defer twin.deinit();
    const copy = try Dialog.start(alloc, twin, false, &names, capacity);
    defer copy.deinit();
    try fails(error.DifferentPath, map.select(try capture(copy, 0x031), &limits));
    var short = p.data.DerivationLimits{ .max_work = 12 };
    try fails(error.Exhausted, map.select(trial, &short));
    try play(trial, .replay, &.{ false, true, true });
}

test "§9.6 an equal-depth path to the same request can change a later client" {
    const types = signatures ++ [_]d.Signature{
        .{ .input = .bit, .output = callback },
        .{ .input = callback, .output = callback },
    };
    var blocks = service ++ [_]d.Block{
        client(&.{portal}),
        service[observe],
        client(&.{ close(up, 1), call(2, 0), close(observe, 1), call(4, 0) }),
        .{
            .signature = 2,
            .capture = .natural_cell,
            .body = &.{close(setup, 1)},
            .result = 2,
            .branch = .{ .when = 0, .target = setup + 2 },
        },
        client(&.{ close(inner, 1), close(down, 1), call(3, 2), close(first, 1), call(5, 4) }),
        client(&.{ close(inner, 1), close(down, 1), call(3, 2), close(first + 1, 1), call(5, 4) }),
        .{ .signature = 3, .capture = .natural_cell, .body = &.{close(setup + 1, 1)}, .result = 2 },
    };
    blocks[0].body = &.{ .zero, .{ .fresh = 1 }, close(setup - 1, 2), call(3, 0), call(4, 0) };
    blocks[0].result = 5;
    blocks[setup].result = 6;
    blocks[setup + 1].result = 6;
    const program = try withSignatures(alloc, &blocks, "select client", &types);
    defer program.deinit();
    const a = try Dialog.start(alloc, program, false, &names, capacity);
    defer a.deinit();
    const b = try Dialog.start(alloc, program, true, &names, capacity);
    defer b.deinit();
    const left = try install(a, 0, 0);
    const right = try install(b, 0, 0);
    var limits = Limits{};
    var map = try compiler.compileReturns(alloc, left, 1, windows[0..2], &limits);
    defer map.deinit(alloc);
    try fails(error.DifferentPath, map.select(right, &limits));
    _ = try map.select(left, &limits);
    try play(left, .separate, &.{false});
    try play(right, .separate, &.{true});
}

fn unsupported(blocks: []const d.Block) !void {
    const program = try checked(alloc, blocks, "unsupported private interval");
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0xfff);
    var limits = p.data.DerivationLimits{};
    const failed = compiler.compileReturns(alloc, trial, 1, &windows, &limits);
    try std.testing.expectError(error.Unsupported, failed);
    const literal = try trial.fork(alloc, false, capacity);
    defer literal.deinit();
    var fuel: usize = 2048;
    _ = try observeInside(literal, &fuel);
}

test "§9.6 a private interval cannot silently drop work or cross service cells" {
    var blocks = comptime terms(.replay);
    const extra = [_]d.Op{ close(inner, 1), close(down, 1), call(3, 2), close(up, 1), call(5, 4) };
    blocks[setup + 1].body = &(extra ++ [_]d.Op{.{ .copy = 6 }});
    blocks[setup + 1].result = 7;
    try unsupported(&blocks);

    blocks[setup + 1].body = &.{
        .zero, .{ .fresh = 2 }, close(inner, 3), close(down, 1), call(5, 4),
    };
    blocks[setup + 1].result = 6;
    try unsupported(&blocks);
}

test "§9.6 a copied callback preserves the pending branch on both return paths" {
    var blocks = comptime terms(.replay);
    blocks[down].body = service[down].body[0..5] ++ [_]d.Op{
        .{ .copy = 0 }, .{ .copy = 7 }, call(8, 6),
    };
    const program = try checked(alloc, &blocks, "copied callback");
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0x031);
    try play(trial, .replay, &.{ false, true, true });
    var limits = Limits{};
    var map = try compiler.compileReturns(alloc, trial, 1, &windows, &limits);
    defer map.deinit(alloc);
    for ([_]u12{ 0, 0x031, 0x301, 0xfff }) |flags| try checkHistory(program, flags, &map);
}

test "§9.6 a new closure with the same code and capture is not the copied callback" {
    const base = comptime terms(.replay);
    var blocks = base ++ [_]d.Block{base[down]};
    blocks[setup + 1].body = &.{ close(inner, 1), close(base.len, 1), call(3, 2) };
    blocks[base.len].body = service[down].body[0..5] ++ [_]d.Op{ close(inner, 1), call(7, 6) };
    const program = try checked(alloc, &blocks, "substitute callback");
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0x031);
    var limits = Limits{};
    try fails(error.Unsupported, trial.returnPath(&limits));
    try fails(error.Unsupported, compiler.compileReturns(alloc, trial, 1, &windows, &limits));
    try play(trial, .replay, &.{ false, true, true });
}

fn firstBoundary(comptime capture_cell: d.Op) d.Block {
    var block = comptime client(&.{
        .zero,           capture_cell, close(setup + 4, 1), close(down, 1), call(5, 4),
        close(first, 3), call(7, 6),
    });
    block.result = 8;
    return block;
}

test "§9.6 a fresh zero cell cannot replace the copied cell at a later client" {
    var blocks = comptime terms(.replay);
    blocks[setup + 7] = firstBoundary(.{ .fresh = 2 });
    try unsupported(&blocks);
}

test "§9.6 a captured service must be zero in the live record image" {
    var blocks = comptime terms(.replay);
    var body: [10]d.Op = @splat(call(2, 0));
    body[0] = close(up, 1);
    for ([_]usize{ 2, 4, 6 }) |count| {
        errdefer std.debug.print("extra increments={d}\n", .{count});
        const ops = body[0 .. count + 4];
        @memset(ops[1 .. count + 1], call(2, 0));
        ops[count + 1] = close(inner, 1);
        ops[count + 2] = close(down, 1);
        ops[count + 3] = call(count + 4, count + 3);
        blocks[setup + 1].body = ops;
        blocks[setup + 1].result = 1 + ops.len;
        try unsupported(&blocks);
    }
}

test "§9.6 private compensation cannot depend on the callback result or a stale guard" {
    var blocks = comptime terms(.replay);
    blocks[down].branch.?.when = 7;
    try unsupported(&blocks);
    blocks[down].branch.?.when = 6;
    try unsupported(&blocks);
    blocks[down].branch.?.when = 3;
    blocks[down].branch.?.target = up_if;
    try unsupported(&blocks);
}

test "§10.3 returning a path spends the entire shared budget before publishing" {
    const program = try issue(alloc, .replay);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0x031);
    var measure = p.data.DerivationLimits{};
    var baseline = try compiler.compileReturns(alloc, trial, 1, &windows, &measure);
    defer baseline.deinit(alloc);
    const used = (p.data.DerivationLimits{}).max_work - measure.max_work;
    var short = p.data.DerivationLimits{ .max_work = used - 1 };
    try std.testing.expectError(
        error.Exhausted,
        compiler.compileReturns(alloc, trial, 1, &windows, &short),
    );
    var exact = p.data.DerivationLimits{ .max_work = used };
    var retry = try compiler.compileReturns(alloc, trial, 1, &windows, &exact);
    defer retry.deinit(alloc);
    try equal(0, exact.max_work);
    const expected = try baseline.select(trial, &measure);
    const selected = try retry.select(trial, &measure);
    try equal(expected.state, selected.state);
    try play(trial, .replay, &.{ false, true, true });
}

const Periodic = p.run.context.Periodic;
const Pair = p.data.context.Pair;
const Limits = p.data.DerivationLimits;
const fails = std.testing.expectError;

test "§10.3 return maps give back scratch through verification and publication" {
    const program = try issue(alloc, .replay);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0x031);
    var measure = Limits{};
    var reference = try compiler.compileReturns(alloc, trial, 1, &windows, &measure);
    defer reference.deinit(alloc);
    const verify_cost = (Limits{}).max_work - measure.max_work;
    const expected = try reference.select(trial, &measure);
    const storage = try alloc.alignedAlloc(u8, .@"16", 2 << 20);
    defer alloc.free(storage);
    for ([_]bool{ true, false }) |shared| {
        for (1..9) |prefix| {
            var fixed = std.heap.FixedBufferAllocator.init(storage[0..32772]);
            const a = if (shared) fixed.threadSafeAllocator() else fixed.allocator();
            const saved = try a.alloc(u8, prefix);
            @memset(saved, 37);
            var limits = Limits{};
            const small = compiler.compileReturns(a, trial, 1, &windows, &limits);
            try fails(error.OutOfMemory, small);
            try equal(prefix, fixed.end_index);
            fixed.buffer.len = storage.len;
            const m = reference.machine;
            const cost = verify_cost + m.entries.len + m.cells.len;
            for ([_]u64{ verify_cost - 1, cost - 1 }) |work| {
                limits = .{ .max_work = work };
                const short = compiler.compileReturns(a, trial, 1, &windows, &limits);
                try fails(error.Exhausted, short);
                try equal(prefix, fixed.end_index);
            }
            for (0..2) |_| {
                limits = .{ .max_work = cost };
                var map = try compiler.compileReturns(a, trial, 1, &windows, &limits);
                try equal(0, limits.max_work);
                try equal(prefix + map.machine.storage.len, fixed.end_index);
                @memset(storage[fixed.end_index..], 0xab);
                try equal(expected.state, (try map.select(trial, &measure)).state);
                try std.testing.expectEqualSlices(u32, m.entries, map.machine.entries);
                const Cell = p.data.context.periodic.Cell;
                try std.testing.expectEqualSlices(Cell, m.cells, map.machine.cells);
                map.deinit(a);
                try equal(prefix, fixed.end_index);
                try expect(std.mem.allEqual(u8, saved, 37));
            }
        }
    }
}

fn optional(target: usize) d.Block {
    var block = comptime client(&.{ close(observe, 1), call(2, 0), park });
    block.branch = .{ .when = 4, .target = target };
    return block;
}

fn policies() !*const Checked {
    return policiesFor(comptime terms(.separate));
}

fn policiesFor(base: [setup + 24]d.Block) !*const Checked {
    const one = base.len;
    const two = one + 1;
    var blocks = base ++ [_]d.Block{
        client(&.{ close(observe, 1), close(down, 1), call(3, 2) }),
        client(&.{ close(two + 1, 1), close(down, 1), call(3, 2) }),
        client(&.{ close(observe, 1), call(2, 0), close(one, 1), call(4, 0) }),
    };
    blocks[first] = optional(one);
    blocks[first + 1] = service[observe];
    blocks[first + 2] = optional(two);
    return checked(alloc, &blocks, "two independent choices at return boundaries");
}

const Policy = enum {
    a,
    b,
    sequential,

    fn lower(mode: Policy, trial: *const Trial) !compiler.ReturnMap {
        var rights = windows;
        rights[0].down = false;
        rights[1].down = mode != .b;
        rights[2].down = false;
        rights[3].down = mode != .a;
        if (mode == .sequential) rights[3].grant = 2;
        var limits = Limits{};
        const budget: u8 = if (mode == .b) 2 else 1;
        return compiler.compileReturns(alloc, trial, budget, &rights, &limits);
    }

    fn read(branch: *Dialog, machine: *Periodic, fuel: *usize) !void {
        try checkToggle(branch, fuel, (try machine.step(.read)).? == 0);
    }

    fn run(mode: Policy, trial: *const Trial, cursor: Periodic) !void {
        try mode.exercise(trial, cursor, mode != .b);
        if (mode == .sequential) try mode.exercise(trial, cursor, false);
    }

    fn exercise(mode: Policy, trial: *const Trial, cursor: Periodic, take_first: bool) !void {
        var resources = capacity;
        resources.cells = 7;
        resources.closures = 96;
        const branch = try trial.fork(alloc, false, resources);
        defer branch.deinit();
        var fuel: usize = 2048;
        var machine = cursor;
        try fails(error.Refused, machine.step(.down));
        for (1..4) |site| {
            try equal(null, try machine.step(.ret));
            try read(branch, &machine, &fuel);
            if (site == 2) {
                try fails(error.Refused, machine.step(.down));
                continue;
            }
            const take = if (site == 1) take_first else mode != .a;
            const q = try request(branch, 2, &fuel);
            try expect(try branch.reply(q, take, &fuel));
            const count: usize = if (!take) 0 else if (site == 1) 1 else 2;
            if (site == 1 and !take and mode == .sequential) {
                var alternative = machine;
                try equal(null, try alternative.step(.down));
                try fails(error.Refused, alternative.step(.down));
                continue;
            }
            for (0..count) |_| {
                try equal(null, try machine.step(.down));
                try read(branch, &machine, &fuel);
            }
            try fails(error.Refused, machine.step(.down));
            for (0..count) |_| try equal(null, try machine.step(.ret));
        }
        try finish(branch, &.{}, &fuel);
    }
};

fn issuePolicies(program: *const Checked) ![3]compiler.ReturnMap {
    const guest = try Dialog.start(alloc, program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, 0);
    var a = try Policy.a.lower(trial);
    errdefer a.deinit(alloc);
    var b = try Policy.b.lower(trial);
    errdefer b.deinit(alloc);
    return .{ a, b, try Policy.sequential.lower(trial) };
}

fn actualPair(projection: compiler.Choice, flags: u12) !Pair {
    const maps = [_]*const compiler.ReturnMap{
        projection.left, projection.right, projection.target,
    };
    const guest = try Dialog.start(alloc, maps[0].program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, flags);
    var limits = Limits{};
    var ids: [3]u32 = undefined;
    for (maps, &ids, [_]Policy{ .a, .b, .sequential }) |map, *id, mode| {
        const selected = try map.select(trial, &limits);
        id.* = selected.state;
        try mode.run(trial, selected);
    }
    const result = try projection.image(trial, &limits);
    try equal(@as(u64, ids[0]) << 32 | ids[1], result.old);
    try equal(ids[2], result.target);
    return result;
}

fn checkChoice(
    table: p.data.context.Refinement,
    pair: Pair,
    cells: []const c.Cell,
) !void {
    const label = try table.save(pair.old, pair.target);
    var storage: [2]u32 = undefined;
    const change = try Periodic.Conversion.init(cells, table, pair.old, &storage);
    try equal(pair.target, (try change.resolve(label)).state);
    if (label == null) return;
    try fails(error.MissingSupport, change.resolve(null));
    try fails(error.MissingSupport, table.save(pair.old, null));
    const saved = storage;
    try fails(error.Refused, change.follow(.down));
    try fails(error.InconsistentObservation, change.follow(.{ .read = 1 }));
    try equal(saved, storage);

    var actual = try change.resolve(label);
    for ([_]Periodic.Observation{ .ret, .down, .ret, .ret, .ret }) |move| {
        try change.follow(move);
        _ = try actual.step(move);
        try equal(actual.state, (try change.resolve(label)).state);
    }
    try fails(error.MissingSupport, change.resolve(null));
    try expect(pair.target != actual.state);
    for (0..2) |_| {
        try change.follow(.down);
        _ = try actual.step(.down);
    }
    try fails(error.MissingSupport, change.resolve(null));
    try change.follow(.{ .read = (try actual.step(.read)).? });
    try equal(actual.state, (try change.resolve(null)).state);
    try fails(error.InconsistentObservation, change.resolve(label.? ^ 1));

    const later = try Periodic.Conversion.init(cells, table, pair.old, &storage);
    try later.follow(.up);
    const after = try later.resolve(null);
    try equal(cells[@intCast(pair.target)].up, after.state);
}

test "§9.7 a copied cell at the first boundary supports choice and sequencing" {
    var blocks = comptime terms(.separate);
    blocks[setup + 7] = firstBoundary(.{ .copy = 1 });
    const program = try policiesFor(blocks);
    defer program.deinit();
    var maps = try issuePolicies(program);
    defer for (0..3) |i| maps[2 - i].deinit(alloc);
    var limits = Limits{};
    var solution = try compiler.compileChoice(alloc, &maps[0], &maps[1], &maps[2], &limits);
    defer solution.deinit();
    for ([_]u12{ 0, 0x031, 0x301, 0xfff }) |flags| _ = try actualPair(solution, flags);
}

test "§9.7 choose or sequence on twelve real calls and update the exact possible images" {
    const program = try policies();
    defer program.deinit();
    var maps = try issuePolicies(program);
    defer for (0..3) |i| maps[2 - i].deinit(alloc);
    var limits = Limits{};
    var solution = try compiler.compileChoice(alloc, &maps[0], &maps[1], &maps[2], &limits);
    defer solution.deinit();
    const pairs = try alloc.alloc(Pair, 4096);
    defer alloc.free(pairs);
    var plain: [64]?u64 = @splat(null);
    var target: [128]?u64 = @splat(null);
    for (pairs, 0..) |*pair, i| {
        errdefer std.debug.print("choice {x}\n", .{i});
        const flags: u12 = @intCast(i);
        pair.* = try actualPair(solution, flags);
        const code: u7 = @bitCast(@import("oracle").pending.observe(flags));
        const old = code & 63;
        if (plain[old]) |id| try equal(id, pair.old);
        plain[old] = pair.old;
        if (target[code]) |id| try equal(id, pair.target);
        target[code] = pair.target;
    }
    const table = solution.supplement.table;
    try compiler.verifyRefinement(alloc, pairs, table, &limits);
    try equal(16, table.old_count);
    try equal(19, table.joint_count);
    try equal(2, table.alphabet);
    var split: usize = 0;
    var single: usize = 0;
    for (plain) |entry| {
        const id = entry orelse continue;
        if (try table.width(id) == 1) single += 1 else split += 1;
    }
    try equal(13, single);
    try equal(3, split);
    for (pairs) |pair| try checkChoice(table, pair, maps[2].machine.cells);
    try checkDeposits(solution);
}

test "§11.2 conversion keeps every possible label until the whole observation is valid" {
    const pairs = [_]Pair{
        .{ .old = 5, .target = 0 },
        .{ .old = 5, .target = 1 },
        .{ .old = 8, .target = 2 },
    };
    var limits = Limits{};
    var solved = try compiler.compileRefinement(alloc, &pairs, &limits);
    defer solved.deinit();
    const table = solved.table;
    const sort = c.Sort{ .site = 0, .remaining = 0, .depth = 0 };
    const cells = [_]c.Cell{
        .{ .sort = sort, .read = 0, .up = 2, .ret = 2 },
        .{ .sort = sort, .read = 1, .up = 2, .down = 3 },
        .{ .sort = sort, .read = 0, .up = 0 },
    };
    const init = Periodic.Conversion.init;
    var scratch: [2]u32 = .{ 5, 7 };
    try fails(error.NoSpace, init(&cells, table, 5, scratch[0..1]));
    try fails(error.UnreachableInput, init(&cells, table, 0, &scratch));
    try fails(error.InvalidMachine, init(cells[0..1], table, 5, &scratch));
    try equal([2]u32{ 5, 7 }, scratch);
    const change = try init(&cells, table, 5, &scratch);
    try fails(error.InvalidLabel, change.resolve(2));
    try fails(error.Refused, change.follow(.ret));
    try equal([2]u32{ 0, 1 }, scratch);
    try change.follow(.{ .read = 1 });
    try fails(error.InvalidMachine, change.follow(.down));
    try equal(1, (try change.resolve(null)).state);
    try change.follow(.up);
    try equal(2, (try change.resolve(null)).state);
    try fails(error.InconsistentObservation, change.resolve(0));
    const single = try init(&cells, table, 8, &scratch);
    try fails(error.InvalidLabel, single.resolve(0));
    try equal(2, (try single.resolve(null)).state);
}

test "§11.2 follow every four-command history without losing a surviving label" {
    const word = [_]u8{ 0, 0, 1 };
    var limits = Limits{};
    var machine = try compiler.compilePeriodic(alloc, .{
        .sites = &.{.{ .width = 0 }},
        .initial = 0,
        .read = &word,
    }, &limits);
    defer machine.deinit(alloc);
    var pairs: [word.len]Pair = undefined;
    var entry = machine.entries[0];
    for (&pairs) |*pair| {
        pair.* = .{ .old = 9, .target = entry };
        entry = machine.cells[entry].up;
    }
    var solution = try compiler.compileRefinement(alloc, &pairs, &limits);
    defer solution.deinit();
    const table = solution.table;
    try equal(3, try table.width(9));
    const inputs = [_]Periodic.Observation{
        .up, .down, .ret, .{ .read = 0 }, .{ .read = 1 }, .{ .read = 2 },
    };
    for (0..std.math.pow(usize, inputs.len, 4)) |seed| {
        var storage: [3]u32 = undefined;
        const change = try Periodic.Conversion.init(machine.cells, table, 9, &storage);
        var possible: u3 = 7;
        var increments: usize = 0;
        var code = seed;
        for (0..4) |event| {
            const input = inputs[code % inputs.len];
            errdefer std.debug.print("seed={d}, event={d}, move={any}\n", .{ seed, event, input });
            code /= inputs.len;
            switch (input) {
                .up => {
                    try change.follow(input);
                    increments += 1;
                },
                .down, .ret => try fails(error.Refused, change.follow(input)),
                .read => |bit| {
                    var left = possible;
                    for (0..word.len) |i| {
                        if (word[(i + increments) % word.len] != bit)
                            left &= ~(@as(u3, 1) << @intCast(i));
                    }
                    if (left == 0) {
                        try fails(error.InconsistentObservation, change.follow(input));
                    } else {
                        try change.follow(input);
                        possible = left;
                    }
                },
            }
            var last: u64 = undefined;
            for (pairs, 0..) |pair, i| {
                const label = try table.save(pair.old, pair.target);
                if (possible & (@as(u3, 1) << @intCast(i)) == 0) {
                    try fails(error.InconsistentObservation, change.resolve(label));
                    continue;
                }
                last = pairs[(i + increments) % pairs.len].target;
                try equal(last, (try change.resolve(label)).state);
            }
            if (@popCount(possible) > 1)
                try fails(error.MissingSupport, change.resolve(null))
            else
                try equal(last, (try change.resolve(null)).state);
        }
    }
}

const custody = p.host.context;
const Grant = compiler.Choice.Grant;
const required = Grant{ .revision = 31, .right = 17, .retention = .guaranteed };

fn withdrawBeforeSave(maps: compiler.Choice, trial: *const Trial) !void {
    var slot = custody.Slot{};
    var limits = Limits{};
    const prepared = try maps.prepare(trial, required, &slot, &limits);
    const reservation = prepared.reservation.?;
    const owner = reservation.owner;
    const permit = reservation.permit;
    try fails(error.NotCommitted, owner.obtain(permit, prepared.scope));
    try owner.withdraw(permit);
    try fails(error.Withdrawn, owner.commit(permit, prepared.scope));
    try fails(error.Withdrawn, owner.obtain(permit, prepared.scope));
    try Policy.a.run(trial, try maps.left.select(trial, &limits));

    var expires = required;
    expires.retention = .optional;
    const offered = try maps.prepare(trial, expires, &slot, &limits);
    const current = offered.reservation.?;
    try equal(owner, current.owner);
    try fails(error.WrongPermit, owner.commit(permit, prepared.scope));
    try owner.commit(current.permit, offered.scope);
    try owner.withdraw(current.permit);
    try fails(error.Withdrawn, owner.obtain(current.permit, offered.scope));
    try Policy.b.run(trial, try maps.right.select(trial, &limits));

    const cut = try trial.checkpoint(alloc, 8192);
    defer cut.deinit();
    const cold = try Trial.restore(alloc, maps.left.program, cut.bytes, cut.point, .{
        .capacity = capacity,
    });
    defer cold.deinit();
    try equal(null, cold.trial().subject());
    try fails(error.Inert, maps.prepare(cold.trial(), required, &slot, &limits));
    try equal(try maps.image(trial, &limits), try maps.image(cold.trial(), &limits));
}

fn deposit(
    maps: compiler.Choice,
    flags: u12,
    slot: *custody.Slot,
) !compiler.Choice.Prepared {
    const guest = try Dialog.start(alloc, maps.left.program, false, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest, flags);
    var limits = Limits{};
    if (flags == 0x011) try withdrawBeforeSave(maps, trial);
    const prepared = try maps.prepare(trial, required, slot, &limits);
    if (prepared.reservation) |r| {
        var stale = prepared.scope;
        stale.revision -= 1;
        try fails(error.WrongScope, r.owner.commit(r.permit, stale));
        try fails(error.NotCommitted, r.owner.obtain(r.permit, prepared.scope));
        try r.owner.commit(r.permit, prepared.scope);
        try r.owner.commit(r.permit, prepared.scope);
        try fails(error.Required, r.owner.withdraw(r.permit));
        try fails(error.Occupied, maps.prepare(trial, required, slot, &limits));
    }
    return prepared;
}

fn checkDeposits(maps: compiler.Choice) !void {
    const table = maps.supplement.table;
    var slots: [2]custody.Slot = @splat(.{});
    const single = try deposit(maps, 0, &slots[0]);
    try equal(null, single.reservation);
    try expect(!slots[0].initialized);
    const x = try deposit(maps, 0x011, &slots[0]);
    const y = try deposit(maps, 0x611, &slots[1]);
    try equal(x.scope.old, y.scope.old);
    try expect(x.scope.subject != y.scope.subject);
    const rx = x.reservation.?;
    const ry = y.reservation.?;
    try fails(error.WrongPermit, rx.owner.obtain(ry.permit, x.scope));
    try fails(error.WrongScope, ry.owner.obtain(ry.permit, x.scope));
    var stale = x.scope;
    stale.right -= 1;
    try fails(error.WrongScope, rx.owner.obtain(rx.permit, stale));
    stale = x.scope;
    stale.old += 1;
    try fails(error.WrongScope, rx.owner.obtain(rx.permit, stale));

    const left = try rx.owner.obtain(rx.permit, x.scope);
    const right = try ry.owner.obtain(ry.permit, y.scope);
    try equal(left ^ 1, right);
    var scratch: [2]u32 = undefined;
    const cells = maps.target.machine.cells;
    const change = try Periodic.Conversion.init(cells, table, x.scope.old, &scratch);
    for ([_]Periodic.Observation{ .ret, .down, .ret, .ret, .ret }) |fact| {
        try change.follow(fact);
    }
    try fails(error.MissingSupport, change.resolve(null));
    for ([_]u32{ left, right }, [_]u8{ 0, 1 }) |label, seen| {
        var cursor = try change.resolve(label);
        try equal(null, try cursor.step(.down));
        try equal(null, try cursor.step(.down));
        try equal(seen, (try cursor.step(.read)).?);
    }
}

fn buildChoice(a: std.mem.Allocator, maps: *const [3]compiler.ReturnMap) !void {
    var limits = Limits{};
    var result = try compiler.compileChoice(a, &maps[0], &maps[1], &maps[2], &limits);
    defer result.deinit();
    try equal(19, result.supplement.table.joint_count);
}

fn fixedChoice(
    maps: *const [3]compiler.ReturnMap,
    storage: []u8,
    prefix: usize,
    shared: bool,
    allowed: bool,
) !void {
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    const a = if (shared) fixed.threadSafeAllocator() else fixed.allocator();
    const prior = try a.alloc(u8, prefix);
    @memset(prior, 37);
    errdefer std.debug.print("prefix={} shared={} len={} end={}\n", .{
        prefix, shared, storage.len, fixed.end_index,
    });
    for (0..2) |_| {
        if (allowed) {
            var limits = Limits{ .max_states = 18 };
            const interrupted = compiler.compileChoice(a, &maps[0], &maps[1], &maps[2], &limits);
            try fails(error.Exhausted, interrupted);
            try equal(prefix, fixed.end_index);
            limits = .{};
            var choice = try compiler.compileChoice(a, &maps[0], &maps[1], &maps[2], &limits);
            defer choice.deinit();
            try equal(19, choice.supplement.table.joint_count);
            try equal(prefix + 19 * @sizeOf(Pair), fixed.end_index);
        } else {
            try fails(error.OutOfMemory, buildChoice(a, maps));
        }
        try equal(prefix, fixed.end_index);
        try expect(std.mem.allEqual(u8, prior, 37));
    }
}

test "§10.3 every choice reservation returns its scratch for the next compilation" {
    const program = try policies();
    defer program.deinit();
    var maps = try issuePolicies(program);
    defer for (0..3) |i| maps[2 - i].deinit(alloc);
    const table = 4096 * @sizeOf(Pair);
    const peak = 2 * table + 19 * @sizeOf(Pair);
    const storage = try alloc.alignedAlloc(u8, .of(Pair), peak + 128);
    defer alloc.free(storage);
    for ([_]bool{ true, false }) |shared| {
        for (1..17) |prefix| {
            const exact = std.mem.alignForward(usize, prefix + peak, @alignOf(Pair));
            for ([_]usize{ prefix, prefix + table, exact - 1 }) |end| {
                try fixedChoice(&maps, storage[0..end], prefix, shared, false);
            }
            try fixedChoice(&maps, storage[0..exact], prefix, shared, true);
            try fixedChoice(&maps, storage, prefix, shared, true);
        }
    }
    if (@import("builtin").cpu.arch == .wasm32) {
        if (@wasmMemoryGrow(0, 65536 - @wasmMemorySize(0)) == -1) return error.OutOfMemory;
        const start: [*]u8 = @ptrFromInt(8192);
        const span = start[0..0xffffdff0];
        for ([_]bool{ false, true }) |shared| {
            for ([_]usize{ 0, 1, 7, 8, 4096, 32768, peak - 1, peak, peak + 1 }) |free| {
                var fixed = std.heap.FixedBufferAllocator.init(span);
                const a = if (shared) fixed.threadSafeAllocator() else fixed.allocator();
                const before = span.len - free;
                fixed.end_index = before;
                if (free < peak) {
                    try fails(error.OutOfMemory, buildChoice(a, &maps));
                } else {
                    try buildChoice(a, &maps);
                }
                try equal(before, fixed.end_index);
            }
        }
        const last: [*]u8 = @ptrFromInt(0xfffc0000);
        try fixedChoice(&maps, last[0..262144], 262144 - peak, true, true);
        try fixedChoice(&maps, last[0..262144], 262145 - peak, true, false);
        try fixedChoice(&maps, last[0..262144], 1, true, true);
        try fixedChoice(&maps, last[0..262143], 1, true, true);
        try fixedChoice(&maps, last[0..262143], 1, false, true);
    }
}

test "§10.3 two compilers can share one fixed buffer with room for one choice" {
    const Race = struct {
        a: std.mem.Allocator,
        maps: *const [3]compiler.ReturnMap,
        start: std.atomic.Value(bool) = .init(false),
        results: [2]anyerror!compiler.Choice = undefined,

        fn compete(self: *@This(), index: usize) void {
            const m = self.maps;
            var budget = Limits{};
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
            self.results[index] = compiler.compileChoice(self.a, &m[0], &m[1], &m[2], &budget);
        }
    };
    const program = try policies();
    defer program.deinit();
    var maps = try issuePolicies(program);
    defer for (0..3) |i| maps[2 - i].deinit(alloc);
    const peak = (2 * 4096 + 19) * @sizeOf(Pair);
    const storage = try alloc.alignedAlloc(u8, .of(Pair), peak + @alignOf(Pair));
    defer alloc.free(storage);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    const a = fixed.threadSafeAllocator();
    const prior = try a.create(u8);
    prior.* = 37;
    for (0..8) |_| {
        var race = Race{ .a = a, .maps = &maps };
        if (@import("builtin").single_threaded) {
            race.start.store(true, .release);
            race.compete(0);
            race.compete(1);
        } else {
            const other = try std.Thread.spawn(.{}, Race.compete, .{ &race, 0 });
            race.start.store(true, .release);
            race.compete(1);
            other.join();
        }
        const winner: usize = if (race.results[0]) |_| 0 else |_| 1;
        try fails(error.OutOfMemory, race.results[winner ^ 1]);
        var choice = try race.results[winner];
        try equal(19, choice.supplement.table.joint_count);
        try equal(1 + 19 * @sizeOf(Pair), fixed.end_index);
        choice.deinit();
        try equal(1, fixed.end_index);
        try equal(37, prior.*);
    }
}

test "§9.7 choice scratch is temporary across failure, success and a withdrawn byte" {
    const program = try policies();
    defer program.deinit();
    var maps = try issuePolicies(program);
    defer for (0..3) |i| maps[2 - i].deinit(alloc);
    try std.testing.checkAllAllocationFailures(alloc, buildChoice, .{&maps});
    const frontier = 2 * 4096 * @sizeOf(Pair);
    const retained = 19 * @sizeOf(Pair);
    const storage = try alloc.alignedAlloc(u8, .of(Pair), frontier + retained + 8);
    defer alloc.free(storage);
    for (1..9) |prefix| {
        @memset(storage[0..prefix], 37);
        var fixed = std.heap.FixedBufferAllocator.init(storage);
        fixed.end_index = prefix;
        var limits = Limits{ .max_frontier_bytes = frontier - 1 };
        const a = fixed.allocator();
        const short = compiler.compileChoice(a, &maps[0], &maps[1], &maps[2], &limits);
        try fails(error.Exhausted, short);
        try equal(prefix, fixed.end_index);
        limits.max_frontier_bytes = frontier;
        var result = try compiler.compileChoice(a, &maps[0], &maps[1], &maps[2], &limits);
        try equal(frontier, limits.max_frontier_bytes);
        try equal(prefix + retained, fixed.end_index);
        result.deinit();
        try equal(prefix, fixed.end_index);
        if (prefix == 8) {
            fixed.buffer.len -= 1;
            try fails(error.OutOfMemory, buildChoice(a, &maps));
            try equal(prefix, fixed.end_index);
        }
        for (storage[0..prefix]) |byte| try equal(37, byte);
    }
    const other = try policies();
    defer other.deinit();
    const guest = try Dialog.start(alloc, other, false, &names, capacity);
    defer guest.deinit();
    var foreign = try Policy.a.lower(try capture(guest, 0));
    defer foreign.deinit(alloc);
    var limits = Limits{};
    const mixed = compiler.compileChoice(alloc, &maps[0], &maps[1], &foreign, &limits);
    try fails(error.DifferentPath, mixed);
}

test "§10.3 releasing any choice scratch may expire the proposal before it escapes" {
    const Timer = @import("oracle").ExpireOnFree;
    const program = try policies();
    defer program.deinit();
    var maps = try issuePolicies(program);
    defer for (0..3) |i| maps[2 - i].deinit(alloc);

    var counter = Timer{ .skip = std.math.maxInt(usize) };
    var budget = Limits{};
    var valid = try compiler.compileChoice(
        counter.allocator(),
        &maps[0],
        &maps[1],
        &maps[2],
        &budget,
    );
    defer valid.deinit();
    const releases = std.math.maxInt(usize) - counter.skip;
    try expect(releases > 0);
    for (0..releases) |skip| {
        errdefer std.debug.print("choice release={d}/{d}\n", .{ skip, releases });
        var timer = Timer{ .skip = skip };
        var limits = Limits{ .expired = &timer.signal };
        const result = compiler.compileChoice(
            timer.allocator(),
            &maps[0],
            &maps[1],
            &maps[2],
            &limits,
        );
        if (result) |choice| {
            var issued = choice;
            defer issued.deinit();
            return error.PublishedAfterExpiration;
        } else |err| try equal(error.Exhausted, err);
        try expect(timer.signal.load(.monotonic));
        try equal((Limits{}).max_frontier_bytes, limits.max_frontier_bytes);
    }
    try equal(19, valid.supplement.table.joint_count);
}

test "§10.2 a genuine subsequent engine cursor cannot replace the one before compensation" {
    const Cursor = p.run.context.Cursor;
    const program = try issue(alloc, .replay);
    defer program.deinit();
    for (histories) |flags| {
        const cut = blk: {
            const guest = try Dialog.start(alloc, program, false, &names, capacity);
            defer guest.deinit();
            const trial = try capture(guest, flags);
            const branch = try trial.fork(alloc, false, capacity);
            defer branch.deinit();
            var fuel: usize = 2048;
            const waiting = try branch.capture(try observeInside(branch, &fuel));
            break :blk try waiting.checkpoint(alloc, 8192);
        };
        defer cut.deinit();
        const input = Cursor.Input{
            .identity = 5,
            .answer = false,
            .capacity = capacity,
            .initial_epoch = 27,
        };
        const limits = Cursor.Limits{ .guest = .{ .capacity = capacity } };
        const active = try Cursor.begin(alloc, program, cut.bytes, cut.point, input, limits.guest);
        defer active.deinit();
        var total: usize = 0;
        for (0..512) |tick| {
            const before = try active.checkpoint(alloc, 16384);
            defer before.deinit();
            const cold = try Cursor.restore(alloc, program, before.bytes, before.point, limits);
            defer cold.deinit();
            var remaining: usize = 512;
            const row = (try cold.pump(&remaining)).observed.record;
            try equal(false, row.right().bit);
            if (tick == 0) total = 512 - remaining;
            try equal(total, tick + 512 - remaining);
            var fuel: usize = 1;
            const event = try active.pump(&fuel);
            if (tick + 1 == total) {
                try equal(false, event.observed.record.right().bit);
                break;
            }
            try equal(Dialog.Event.paused, event);
            const after = try active.checkpoint(alloc, 16384);
            defer after.deinit();
            try Cursor.decodeInert(alloc, program, after.bytes, limits);
            try fails(error.IdentityMismatch, Cursor.restore(
                std.testing.failing_allocator,
                program,
                after.bytes,
                before.point,
                limits,
            ));
        } else return error.MissingToggle;
    }
}
