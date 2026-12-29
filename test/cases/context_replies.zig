const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Dialog = p.run.context.Dialog;
const Checked = p.check.context.CheckedProgram;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const fails = std.testing.expectError;
const pure: d.Signature = .{ .input = .bit, .output = .bit };
const effect: d.Signature = .{ .input = .bit, .output = .bit, .requests = true };
const names = [_]Dialog.Name{@splat(0x62)};
const body = [_]d.Op{
    .{ .request = .{ .site = 0, .payload = 0 } },
    .{ .request = .{ .site = 0, .payload = 0 } },
    .{ .xor_bits = .{ 1, 2 } },
};
const source: d.Program = .{
    .operations = 1,
    .signatures = &.{effect},
    .blocks = &.{.{ .signature = 0, .body = &body, .result = 3 }},
};

test "§6.1 requests require declared effects on every call and transfer" {
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .imports = 0 }));
    var program = source;
    program.operations = 0;
    try fails(error.InvalidSite, Checked.admit(alloc, program, .{}));
    program = source;
    program.signatures = &.{pure};
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    program.signatures = &.{ pure, effect };
    const target: d.Block = .{ .signature = 1, .body = &body, .result = 3 };
    const call: d.Block = .{
        .signature = 0,
        .body = &.{ .{ .close = .{ .block = 1 } }, .{ .call = .{ 1, 0 } } },
        .result = 2,
    };
    program.blocks = &.{ call, target };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    program.blocks = &.{
        .{ .signature = 0, .body = &.{}, .result = 0, .branch = .{ .when = 0, .target = 1 } },
        target,
    };
    try fails(error.UndeclaredEffect, Checked.admit(alloc, program, .{}));
    program.blocks = &.{.{ .signature = 1, .body = &.{
        .{ .fresh = 0 }, .{ .request = .{ .site = 0, .payload = 1 } },
    }, .result = 2 }};
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
}

fn blocked(guest: *Dialog) !Dialog.Request {
    var fuel: usize = 10;
    const r = try guest.pump(&fuel);
    try equal(9, fuel);
    return r.request;
}

fn refuse(guest: *Dialog, wrong: Dialog.Request, current: Dialog.Request) !void {
    var fuel: usize = 20;
    try fails(error.WrongRequest, guest.reply(wrong, false, &fuel));
    try equal(current, (try guest.pump(&fuel)).request);
    try equal(20, fuel);
}

test "§6.2 foreign, changed and stale replies preserve the matching option at both stops" {
    const program = try Checked.admit(alloc, source, .{ .imports = 1 });
    defer program.deinit();
    try fails(error.WrongBindings, p.run.context.Guest.start(alloc, program, true, .{}));
    try fails(error.WrongBindings, Dialog.start(alloc, program, true, &.{}, .{}));
    try fails(error.WrongBindings, Dialog.start(alloc, program, true, &.{
        names[0],
        names[0],
    }, .{}));
    const old = blk: {
        const first = try Dialog.start(alloc, program, true, &names, .{});
        defer first.deinit();
        break :blk try blocked(first);
    };
    for (0..4) |answers| {
        const guest = try Dialog.start(alloc, program, true, &names, .{});
        defer guest.deinit();
        const peer = try Dialog.start(alloc, program, true, &names, .{});
        defer peer.deinit();
        const foreign = try blocked(peer);
        var stale = old;
        for ([_]usize{ 1, 2 }) |mask| {
            var fuel: usize = 0;
            try fails(error.NotWaiting, guest.reply(stale, true, &fuel));
            try expect(try guest.pump(&fuel) == .paused);
            const current = try blocked(guest);
            try equal(stale.name, current.name);
            try equal(stale.payload, current.payload);
            try refuse(guest, stale, current);
            try refuse(guest, foreign, current);
            var changed = current;
            changed.payload = false;
            try refuse(guest, changed, current);
            changed = current;
            changed.name[15] ^= 1;
            try refuse(guest, changed, current);
            const reply = answers & mask != 0;
            try expect(!try guest.reply(current, !reply, &fuel));
            fuel = 1;
            try expect(try guest.reply(current, reply, &fuel));
            try equal(0, fuel);
            try fails(error.NotWaiting, guest.reply(current, reply, &fuel));
            stale = current;
        }
        var fuel: usize = 4;
        try equal(answers == 1 or answers == 2, (try guest.pump(&fuel)).returned);
        try fails(error.NotWaiting, guest.reply(stale, true, &fuel));
        try fails(error.Finished, guest.pump(&fuel));
        try equal(2, fuel);
        try equal(foreign, (try peer.pump(&fuel)).request);
        try equal(2, fuel);
    }
}

fn abandon(a: std.mem.Allocator, program: *const Checked) !void {
    const guest = try Dialog.start(a, program, true, &names, .{});
    defer guest.deinit();
    _ = try blocked(guest);
}

test "§6.2 allocation failure and abandonment leave the immutable program usable" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    try std.testing.checkAllAllocationFailures(alloc, abandon, .{program});
    try abandon(alloc, program);
}

test "§6.2 only a presented request spends the dialog generation" {
    var input = source;
    input.blocks = &.{.{ .signature = 0, .body = &.{
        .{ .fresh = 0 }, .{ .request = .{ .site = 0, .payload = 0 } },
    }, .result = 2 }};
    const program = try Checked.admit(alloc, input, .{});
    defer program.deinit();
    var prior: ?Dialog.Request = null;
    for (0..2) |_| {
        const guest = try Dialog.start(alloc, program, true, &names, .{ .cells = 1 });
        defer guest.deinit();
        for (0..3) |stop| {
            const run = try Dialog.start(alloc, program, true, &names, .{
                .cells = @intFromBool(stop != 2),
            });
            defer run.deinit();
            var fuel = stop;
            if (stop == 2) {
                try fails(error.NoSpace, run.pump(&fuel));
            } else try expect(try run.pump(&fuel) == .paused);
        }
        var fuel: usize = 2;
        const current = (try guest.pump(&fuel)).request;
        if (prior) |old| {
            try refuse(guest, old, current);
            const previous = @backingInt(old.occurrence) >> 64;
            try equal(previous + 1, @backingInt(current.occurrence) >> 64);
        }
        prior = current;
    }
}

test "§5 discard and recreate a paused dialog in the same fixed storage" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    var data: [8192]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&data);
    var prior: ?Dialog.Request = null;
    for (0..32) |_| {
        {
            const guest = try Dialog.start(space.allocator(), program, false, &names, .{
                .frames = 1,
                .values = 4,
                .closures = 0,
                .cells = 1,
            });
            defer guest.deinit();
            const request = try blocked(guest);
            if (prior) |old| try refuse(guest, old, request);
            prior = request;
        }
        try equal(0, space.end_index);
    }
}

const small: p.run.context.Capacity = .{ .frames = 1, .values = 4, .closures = 1, .cells = 1 };

fn suspendPair(space: *std.heap.FixedBufferAllocator) !void {
    const a = space.allocator();
    const program = try Checked.admit(a, source, .{});
    defer program.deinit();
    const admitted = space.end_index;
    {
        const first = try Dialog.start(a, program, true, &names, small);
        defer first.deinit();
        const request = try blocked(first);
        const held = space.end_index;
        {
            const second = try Dialog.start(a, program, false, &names, small);
            defer second.deinit();
            try expect(!(try blocked(second)).payload);
        }
        try equal(held, space.end_index);
        var fuel: usize = 1;
        try expect(try first.reply(request, false, &fuel));
    }
    try equal(admitted, space.end_index);
}

test "§10.3 shared storage returns each prefix on exhaustion and reverse release" {
    var data: [4096]u8 align(16) = undefined;
    for (0..16) |offset| {
        for (offset..data.len + 1) |limit| {
            var space = std.heap.FixedBufferAllocator.init(data[0..limit]);
            const a = space.allocator();
            const prefix = try a.alloc(u8, offset);
            @memset(prefix, 0xb4);
            const result = suspendPair(&space);
            try equal(offset, space.end_index);
            try expect(std.mem.allEqual(u8, prefix, 0xb4));
            result catch |err| switch (err) {
                error.OutOfMemory => continue,
                else => return err,
            };
            break;
        } else return error.NoSuccessfulReservation;
    }
}

test "§10.3 rejected blocks and failed starts restore the caller's mark" {
    var data: [4096]u8 align(16) = undefined;
    var invalid = source;
    invalid.blocks = &.{.{ .signature = 0, .body = &body, .result = 4 }};
    for (0..16) |offset| {
        var space = std.heap.FixedBufferAllocator.init(&data);
        const a = space.allocator();
        _ = try a.alloc(u8, offset);
        try fails(error.InvalidSlot, Checked.admit(a, invalid, .{}));
        try equal(offset, space.end_index);
        const program = try Checked.admit(a, source, .{});
        const admitted = space.end_index;
        var capacity = small;
        capacity.frames = 0;
        try fails(error.NoSpace, Dialog.start(a, program, true, &names, capacity));
        try equal(admitted, space.end_index);
        capacity.frames = std.math.maxInt(usize);
        try fails(error.OutOfMemory, Dialog.start(a, program, true, &names, capacity));
        try equal(admitted, space.end_index);
        const guest = try Dialog.start(a, program, true, &names, small);
        _ = try blocked(guest);
        guest.deinit();
        try equal(admitted, space.end_index);
        program.deinit();
        try equal(offset, space.end_index);
    }
}

test "§10.3 an impossible run leaves occupied storage reusable" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    const max = std.math.maxInt(usize);
    var data: [8192]u8 align(16) = undefined;
    for ([_]usize{ 1024, 2048, 3072 }) |used| {
        var space = std.heap.FixedBufferAllocator.init(&data);
        const prefix = try space.allocator().alloc(u8, used);
        @memset(prefix, 0xa1);
        {
            var arena = std.heap.ArenaAllocator.init(space.allocator());
            defer arena.deinit();
            const variants = [_]std.mem.Allocator{
                space.allocator(),
                space.threadSafeAllocator(),
                arena.allocator(),
            };
            for (variants) |a| {
                for ([_]usize{ max / 4, max / 4 * 3, max - used / 2, max }) |bytes| {
                    var capacity = small;
                    capacity.values = bytes / (2 * @sizeOf(usize));
                    try fails(error.OutOfMemory, Dialog.start(a, program, true, &names, capacity));
                    try equal(used, space.end_index);
                    try expect(std.mem.allEqual(u8, prefix, 0xa1));
                }
                const guest = try Dialog.start(a, program, true, &names, small);
                _ = try blocked(guest);
                guest.deinit();
            }
        }
        try equal(used, space.end_index);
        try expect(std.mem.allEqual(u8, prefix, 0xa1));
    }
}

test "§10.3 repeated refusals on a warm arena leave a smaller guest runnable" {
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    var data: [8192]u8 align(16) = undefined;
    for ([_]usize{ 5, 7, 16 }) |divisor| {
        var space = std.heap.FixedBufferAllocator.init(&data);
        var arena = std.heap.ArenaAllocator.init(space.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const live = try a.alloc(u8, 1);
        live[0] = 57;
        var capacity = small;
        capacity.values = std.math.maxInt(usize) / divisor / (2 * @sizeOf(usize));
        for (0..divisor + 1) |_| {
            try fails(error.OutOfMemory, Dialog.start(a, program, true, &names, capacity));
            try equal(57, live[0]);
        }
        const guest = try Dialog.start(a, program, true, &names, small);
        defer guest.deinit();
        try expect((try blocked(guest)).payload);
        try equal(57, live[0]);
    }
}

test "§10.3 failed admission and startup preserve the last available arena tail" {
    var data: [8192]u8 align(16) = undefined;
    const block: d.Block = .{ .signature = 0, .body = &body, .result = 3 };
    const blocks: [128]d.Block = @splat(block);
    var large = source;
    large.blocks = &blocks;
    for (0..16) |offset| {
        var space = std.heap.FixedBufferAllocator.init(&data);
        var arena = std.heap.ArenaAllocator.init(space.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        a.free(try a.alloc(u8, 2048));
        const prefix = try a.alloc(u8, offset + 1);
        @memset(prefix, 0x93);
        const program = try Checked.admit(a, source, .{});
        defer program.deinit();
        const held = try Dialog.start(a, program, true, &names, small);
        defer held.deinit();
        const request = try blocked(held);
        const rest = try space.allocator().alloc(u8, data.len - space.end_index);
        defer space.allocator().free(rest);
        @memset(rest, 0x52);

        for (0..4) |_| {
            try fails(error.OutOfMemory, Checked.admit(a, large, .{}));
            try fails(error.OutOfMemory, Dialog.start(a, program, true, &names, .{}));
            const next = try Checked.admit(a, source, .{});
            defer next.deinit();
            const guest = try Dialog.start(a, next, false, &names, small);
            defer guest.deinit();
            try expect(!(try blocked(guest)).payload);
        }
        var fuel: usize = 1;
        try expect(try held.reply(request, false, &fuel));
        try expect(std.mem.allEqual(u8, prefix, 0x93));
        try expect(std.mem.allEqual(u8, rest, 0x52));
    }
}

const identity: d.Program = .{
    .signatures = &.{pure},
    .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
};

fn runIdentity(a: std.mem.Allocator, program: *const Checked) !void {
    const guest = try p.run.context.Guest.start(a, program, true, .{
        .frames = 1,
        .values = 128,
        .cells = 0,
        .closures = 0,
    });
    defer guest.deinit();
    var budget: usize = 1;
    try equal(@as(?bool, true), try guest.pump(&budget));
}

test "§10.3 checking a program uses only its final reservation" {
    const program = try Checked.admit(alloc, identity, .{});
    defer program.deinit();
    const copies: [64]d.Op = @splat(.{ .copy = 0 });
    var block: d.Block = .{ .signature = 0, .body = &copies, .result = copies.len };
    const large: d.Program = .{ .signatures = &.{pure}, .blocks = (&block)[0..1] };
    var once = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const image = try Checked.admit(once.allocator(), large, .{});
    image.deinit();
    try expect(!once.has_induced_failure);

    for ([_]usize{ 5000, once.allocated_bytes + 64 }) |limit| {
        for ([_]bool{ false, true }) |thread_safe| {
            var buf: [64 * @sizeOf(d.Op) + 5000]u8 align(16) = undefined;
            var space = std.heap.FixedBufferAllocator.init(buf[0..limit]);
            const child = if (thread_safe) space.threadSafeAllocator() else space.allocator();
            var arena = std.heap.ArenaAllocator.init(child);
            defer arena.deinit();
            const a = arena.allocator();
            const prefix = try a.alloc(u8, 1);
            prefix[0] = 37;
            const header = @sizeOf(@TypeOf(arena.state.used_list.?.*));
            const need = std.mem.alignForward(usize, header + 1 + once.allocated_bytes, 2);
            for (0..4) |_| {
                block.result = copies.len + 1;
                try fails(error.InvalidSlot, Checked.admit(a, large, .{}));
                try equal(1, arena.state.used_list.?.end_index);
                block.result = copies.len;
                if (limit < need) {
                    try fails(error.OutOfMemory, Checked.admit(a, large, .{}));
                } else {
                    (try Checked.admit(a, large, .{})).deinit();
                }
                try equal(1, arena.state.used_list.?.end_index);
                try runIdentity(a, program);
                try equal(37, prefix[0]);
            }
        }
    }
}

test "§10.3 in-place arena growth does not require a representable fallback" {
    const program = try Checked.admit(alloc, identity, .{});
    defer program.deinit();
    const wasm = @import("builtin").cpu.arch == .wasm32;
    const unit = if (wasm) 1 << 20 else 64;
    const bytes = 1920 * unit;
    var local: [if (wasm) 0 else bytes]u8 align(16) = undefined;
    const memory = if (wasm) blk: {
        const start = @wasmMemoryGrow(0, bytes >> 16);
        if (start == -1) return error.OutOfMemory;
        const ptr: [*]u8 = @ptrFromInt(@as(usize, @intCast(start)) << 16);
        break :blk ptr[0..bytes];
    } else &local;
    var space = std.heap.FixedBufferAllocator.init(memory);
    var arena = std.heap.ArenaAllocator.init(space.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const first = a.rawAlloc(768 * unit, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    const second = a.rawAlloc(512 * unit, .@"1", @returnAddress()) orelse return error.OutOfMemory;
    first[0] = 37;
    second[0] = 72;
    const before = space.end_index;
    var large = small;
    large.values = 64 * unit;
    try fails(error.OutOfMemory, Dialog.start(a, program, true, &.{}, large));
    try equal(before, space.end_index);
    try runIdentity(a, program);
    try expect(space.end_index > before);
    try equal(37, first[0]);
    try equal(72, second[0]);
}

test "§10.3 a nonlast arena node can reuse spare storage after a rejected start" {
    const program = try Checked.admit(alloc, identity, .{});
    defer program.deinit();
    var buf: [8192]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&buf);
    const child = space.allocator();
    var arena = std.heap.ArenaAllocator.init(child);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = try a.alloc(u8, 1);
    prefix[0] = 45;
    var spare = std.heap.ArenaAllocator.init(child);
    spare.allocator().free(try spare.allocator().alloc(u8, 4096));
    arena.state.free_list = spare.state.used_list;
    spare.state = .init;
    const stop = try child.alloc(u8, buf.len - space.end_index);
    defer child.free(stop);
    @memset(stop, 0x71);
    const capacity = arena.queryCapacity();
    for (0..4) |_| {
        try fails(error.NoSpace, p.run.context.Guest.start(a, program, true, .{
            .frames = 0,
            .values = 128,
            .cells = 0,
            .closures = 0,
        }));
        try runIdentity(a, program);
        try equal(capacity, arena.queryCapacity());
        try equal(45, prefix[0]);
        try expect(std.mem.allEqual(u8, stop, 0x71));
    }
}

fn measuredSizes() ![2]usize {
    var meter = std.testing.FailingAllocator.init(alloc, .{});
    const a = meter.allocator();
    const program = try Checked.admit(a, identity, .{});
    defer program.deinit();
    const size = meter.allocated_bytes;
    try runIdentity(a, program);
    return .{ size, meter.allocated_bytes - size };
}

fn retryAfterRejection(
    sizes: [2]usize,
    checked: *const Checked,
    seed: usize,
    reject: usize,
) !void {
    const count = 1 + seed % 4;
    const offset = 1 + (seed / 4) % 16;
    const extra = seed / 64;
    const split = extra % 2 == 0;
    const slack = (extra / 2) * 2;
    const copies: [4]d.Op = @splat(.{ .copy = 0 });
    const block: d.Block = .{ .signature = 0, .body = copies[0..count], .result = count + 1 };
    const bad: d.Program = .{ .signatures = &.{pure}, .blocks = (&block)[0..1] };
    var buf: [16384]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&buf);
    const child = space.allocator();
    var once = std.testing.FailingAllocator.init(child, .{});
    var arena = std.heap.ArenaAllocator.init(if (split) child else once.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const head = std.mem.alignForward(usize, sizes[0] + offset + slack, 2);
    _ = try a.alloc(u8, head);
    try expect(arena.reset(.{ .retain_with_limit = head }));
    const prefix = try a.alloc(u8, offset);
    @memset(prefix, 0x5b);
    if (split) {
        var spare = std.heap.ArenaAllocator.init(child);
        _ = try spare.allocator().alloc(u8, sizes[1] + slack + 4);
        try expect(spare.reset(.{ .retain_with_limit = sizes[1] + slack + 4 }));
        arena.state.free_list = spare.state.used_list;
        spare.state = .init;
        _ = try child.alloc(u8, buf.len - space.end_index);
    } else {
        once.fail_index = once.alloc_index;
        once.resize_fail_index = once.resize_index + 1;
    }
    for (0..1 + seed % 3) |_| {
        if (reject == 1) try fails(error.InvalidSlot, Checked.admit(a, bad, .{}));
        if (reject >= 2) try fails(error.NoSpace, p.run.context.Guest.start(a, checked, false, .{
            .frames = if (reject == 2) 0 else 5,
            .values = if (reject == 2) 128 else 0,
            .cells = 0,
            .closures = 0,
        }));
    }
    const program = try Checked.admit(a, identity, .{});
    defer program.deinit();
    try runIdentity(a, program);
    try expect(std.mem.allEqual(u8, prefix, 0x5b));
}

test "§10.3 a rejected program or start preserves a spare node or the only resize" {
    const checked = try Checked.admit(alloc, identity, .{});
    defer checked.deinit();
    const sizes = try measuredSizes();
    for (0..512) |seed| {
        for (0..4) |reject| {
            errdefer std.debug.print("seed={} rejection={}\n", .{ seed, reject });
            try retryAfterRejection(sizes, checked, seed, reject);
        }
    }
}

test "§10.3 direct thread-safe fixed exhaustion through representable requests" {
    const program = try Checked.admit(alloc, identity, .{});
    defer program.deinit();
    var buf: [8192]u8 align(16) = undefined;
    var trials: usize = 0;
    for (0..16) |mark| {
        for ([_]usize{ 2600, 3100, 4000, 7000 }) |bound| {
            var space = std.heap.FixedBufferAllocator.init(buf[0..bound]);
            const a = space.threadSafeAllocator();
            const live = try a.alloc(u8, mark);
            @memset(live, 0x84);
            for ([_]usize{ 4096, 1024 * 1024, std.math.maxInt(usize) / 64 }) |values| {
                const cap: p.run.context.Capacity = .{
                    .frames = 1,
                    .values = values,
                    .cells = 0,
                    .closures = 0,
                };
                for (0..8) |_| {
                    try fails(error.OutOfMemory, p.run.context.Guest.start(a, program, false, cap));
                    try equal(mark, space.end_index);
                    try runIdentity(a, program);
                    try equal(mark, space.end_index);
                    try expect(std.mem.allEqual(u8, live, 0x84));
                    trials += 1;
                }
            }
        }
    }
    try equal(1536, trials);
}

fn checkPage(memory: []u8, checked: *const Checked, seed: usize, usable: bool) !void {
    const offset = seed / 4 % 16;
    var space = std.heap.FixedBufferAllocator.init(memory[seed / 64 ..]);
    const thread_safe = seed & 1 != 0;
    const child = if (thread_safe) space.threadSafeAllocator() else space.allocator();
    const prefix = try child.alloc(u8, offset);
    @memset(prefix, 0x52);
    {
        var arena = std.heap.ArenaAllocator.init(child);
        defer arena.deinit();
        const a = if (seed & 2 != 0) arena.allocator() else child;
        if (usable or thread_safe) {
            const program = try Checked.admit(a, identity, .{});
            defer program.deinit();
            try runIdentity(a, program);
        } else {
            try fails(error.OutOfMemory, Checked.admit(a, identity, .{}));
            try fails(error.OutOfMemory, runIdentity(a, checked));
        }
    }
    if ((seed & 2) == 0 or !(usable or thread_safe)) try equal(offset, space.end_index);
    try expect(std.mem.allEqual(u8, prefix, 0x52));
}

test "§10.3 fixed reservations can be released on the last page" {
    const program = try Checked.admit(alloc, identity, .{});
    defer program.deinit();
    const wasm = @import("builtin").cpu.arch == .wasm32;
    var local: [if (wasm) 0 else 65536]u8 = undefined;
    const memory = if (wasm) blk: {
        if (@wasmMemoryGrow(0, 65536 - @wasmMemorySize(0)) == -1) return error.OutOfMemory;
        const ptr: [*]u8 = @ptrFromInt(0xffff0000);
        break :blk ptr[0..65536];
    } else &local;
    for (0..1024) |seed| {
        try checkPage(memory[0..65535], program, seed, true);
        try checkPage(memory, program, seed, !wasm);
    }
}

test "count-only bit imports occupy constant admission space" {
    var storage: [4096]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&storage);
    const a = space.allocator();
    const prefix = try a.alloc(u8, 1);
    prefix[0] = 17;
    var program = source;
    var used: ?usize = null;
    for ([_]usize{ 1, 4096, std.math.maxInt(usize) }) |count| {
        program.operations = count;
        try fails(error.TooLarge, Checked.admit(a, program, .{ .imports = count - 1 }));
        const checked = try Checked.admit(a, program, .{ .imports = count });
        try equal(count, checked.imports());
        try equal(d.ReplyKind.bit, checked.replyKind(count - 1).?);
        try equal(null, checked.replyKind(count));
        if (used) |size| try equal(size, space.end_index);
        used = space.end_index;
        checked.deinit();
        try equal(1, space.end_index);
        try equal(17, prefix[0]);
    }
}
