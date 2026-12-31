const std = @import("std");
const p = @import("praxis");
const Checked = p.check.context.CheckedProgram;
const Dialog = p.run.context.Dialog;
const Trial = Dialog.Trial;
const wire = p.data.trial_cut;
const alloc = std.testing.allocator;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;
const names = [_]Dialog.Name{"request-input-01".*};
const capacity = p.run.context.Capacity{ .frames = 1, .values = 4, .closures = 0, .cells = 0 };

fn digest(comptime hex: []const u8) [32]u8 {
    return comptime blk: {
        var out: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, hex) catch @compileError("invalid digest");
        break :blk out;
    };
}

const runtime_expected = p.check.Identity{
    .binding = digest("4f80322f4db391116080b4a713c0be0428a93757b9f3b5d313ed75aac7c962e9"),
    .digest = digest("71b21fb67b768b53a4dc411d68b4f2a75d65b09bd24cb24ebe42d3bd3b37341c"),
};

const fixture_body = blk: {
    const zero: [8]u8 = @splat(0);
    const one = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0 };
    const profile = [_]u8{ 2, 0 } ++ runtime_expected.binding;
    const runtime = [_]u8{ 11, 0, 1, 0, 2, 0 } ++ runtime_expected.digest;
    const captured = [_]u8{ 0, 0, 0, 0, 1, 0, 1, 0, 1, 0 } ++ zero;
    const root = [_]u8{ 1, 0, 0, 0, 0, 0 };
    const continuation = [_]u8{ 1, 0, 0, 0, 0, 0 } ++ zero ++ one;
    const frame = zero ++ [_]u8{ 1, 0, 0 } ++ one ++ [_]u8{ 2, 0, 1 };
    const pending = [_]u8{ 0, 0, 0, 0, 1 };
    break :blk profile ++ runtime ++ captured ++ one ++ names[0] ++ root ++
        one ++ continuation ++ frame ++ pending ++ zero ++ zero ++ zero;
};

const fixture_prefix = "PRAX".* ++ [_]u8{ 1, 0, 5, 0, 201, 0, 0, 0, 0, 0, 0, 0 };

const expected = Trial.ExpectedPoint{
    .runtime = runtime_expected,
    .cut = digest("a03fdc97572cc8a22bffc68dad4a043cc0ee81e55760681da4b172fbd43f8214"),
};

const fixture = fixture_prefix ++ expected.cut ++ fixture_body;

fn issue() !*const Checked {
    return issueWith(alloc);
}

fn issueWith(a: std.mem.Allocator) !*const Checked {
    return Checked.issueRuntime(a, .{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .replies = &.{.bit},
        .blocks = &.{.{
            .signature = 0,
            .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .xor_bits = .{ 1, 2 } },
            },
            .result = 3,
        }},
    }, .{}, .{
        .promise = "two replies",
        .rules = "literal",
        .observations = "xor",
        .dependencies = "",
    }, 512);
}

fn capture(guest: *Dialog) !*const Trial {
    var fuel: usize = 16;
    const request = switch (try guest.pump(&fuel)) {
        .request => |r| r,
        else => return error.RequestExpected,
    };
    try equal(names[0], request.name);
    try equal(true, request.payload);
    try equal(.bit, request.reply_kind);
    return guest.capture(request);
}

fn roundTrip(a: std.mem.Allocator, program: *const Checked, trial: *const Trial) !void {
    const saved = try trial.checkpoint(a, fixture.len);
    defer saved.deinit();
    try equal(expected, saved.point);
    try std.testing.expectEqualSlices(u8, &fixture, saved.bytes);
    var input = fixture;
    try Trial.decodeInert(a, program, &input, .{
        .max_bytes = fixture.len,
        .capacity = capacity,
    });
    const restored = try Trial.restore(a, program, &input, expected, .{
        .max_bytes = fixture.len,
        .capacity = capacity,
    });
    defer restored.deinit();
    @memset(&input, 0);
    const copy = try restored.trial().checkpoint(a, fixture.len);
    defer copy.deinit();
    try std.testing.expectEqualSlices(u8, &fixture, copy.bytes);
    const branch = try restored.trial().fork(a, false, capacity);
    defer branch.deinit();
    _ = try capture(branch);
}

test "trial cut matches literal bytes and survives failure at every allocation" {
    const program = try issue();
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, true, &names, capacity);
    defer guest.deinit();
    const trial = try capture(guest);
    try fails(error.TooLarge, trial.checkpoint(alloc, fixture.len - 1));
    try std.testing.checkAllAllocationFailures(alloc, roundTrip, .{ program, trial });
    try roundTrip(alloc, program, trial);
}

fn seal(bytes: []u8) void {
    std.mem.writeInt(u64, bytes[8..16], bytes.len - 48, .little);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(bytes[0..16]);
    hash.update(bytes[48..]);
    hash.final(bytes[16..48]);
}

test "trial cut rejects re-enveloped truncations, trailing bytes and an unreachable cell" {
    const program = try issue();
    defer program.deinit();
    for (0..fixture.len) |i| {
        var bytes = fixture;
        if (i >= 48) seal(bytes[0..i]);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, bytes[0..i], .{}));
    }
    var longer = fixture ++ [_]u8{0};
    seal(&longer);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, &longer, .{}));
    const cell = [_]u8{ 3, 0, 4, 0, 0, 0, 1, 0, 2, 0, 1 };
    var orphan = fixture[0..220].* ++ cell ++ fixture[220..].*;
    orphan[168] = 2;
    seal(&orphan);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, &orphan, .{}));
}

test "trial cut rejects invalid descriptors, tags, slots and pending replies" {
    const program = try issue();
    defer program.deinit();
    for ([_]usize{
        82,  84,  86,  120, 130, 164, 168, 178, 190, 198,
        202, 209, 217, 219, 220, 224, 225, 233, 241,
    }) |at| {
        var bytes = fixture;
        bytes[at] ^= 1;
        seal(&bytes);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, &bytes, .{}));
    }
    var owned_root = fixture[0..209].* ++ [_]u8{ 0, 0, 0, 0 } ++ fixture[209..].*;
    owned_root[208] = 1;
    seal(&owned_root);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, &owned_root, .{}));
    var zero_imports = fixture[0..146].* ++ fixture[162..].*;
    zero_imports[138] = 0;
    seal(&zero_imports);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, &zero_imports, .{}));
    for ([_]usize{ 48, 124, 126, 128, 138, 162, 176, 206 }) |at| {
        var bytes = fixture;
        bytes[at] ^= 1;
        seal(&bytes);
        try fails(error.Unsupported, Trial.decodeInert(alloc, program, &bytes, .{}));
    }
    var bad_value_tag = fixture;
    bad_value_tag[217] = 0;
    seal(&bad_value_tag);
    try fails(error.Unsupported, Trial.decodeInert(alloc, program, &bad_value_tag, .{}));
    for ([_]usize{ 208, 219, 224 }) |at| {
        var bytes = fixture;
        bytes[at] = 2;
        seal(&bytes);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, &bytes, .{}));
    }
    for ([_]usize{ 50, 88 }) |at| {
        var bytes = fixture;
        bytes[at] ^= 1;
        try fails(error.BadDigest, Trial.decodeInert(alloc, program, &bytes, .{}));
        seal(&bytes);
        try fails(error.IdentityMismatch, Trial.decodeInert(alloc, program, &bytes, .{}));
    }
}

test "§10.2 data reader validates tail syntax before semantic resolution" {
    const program = try issue();
    defer program.deinit();
    var refusing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const a = refusing.allocator();

    var bad_entry = fixture;
    bad_entry[120] = 9;
    seal(&bad_entry);
    const hdr = try wire.header(&bad_entry, bad_entry.len);
    const parsed = try wire.parse(hdr.rest, .{});
    try equal(@as(u32, 9), @backingInt(parsed.entry));
    try equal(@as(usize, 1), parsed.frames.len);
    try equal(@as(usize, 0), parsed.nodes.len);
    try fails(error.Malformed, Trial.decodeInert(a, program, &bad_entry, .{}));

    var bad_tail = bad_entry;
    bad_tail[241] = 1;
    seal(&bad_tail);
    try fails(error.Malformed, wire.parse((try wire.header(&bad_tail, bad_tail.len)).rest, .{}));
    try fails(error.Malformed, Trial.decodeInert(a, program, &bad_tail, .{}));

    var bad_dispatch = bad_entry;
    bad_dispatch[206] = 99;
    seal(&bad_dispatch);
    try fails(
        error.Unsupported,
        wire.parse((try wire.header(&bad_dispatch, bad_dispatch.len)).rest, .{}),
    );
    try fails(error.Unsupported, Trial.decodeInert(a, program, &bad_dispatch, .{}));
    try equal(false, refusing.has_induced_failure);
}

test "trial cut bounds bytes, nodes, frame counts and slot capacity before allocation" {
    const program = try issue();
    defer program.deinit();
    var refusing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    const a = refusing.allocator();
    try fails(error.TooLarge, Trial.decodeInert(a, program, &fixture, .{
        .max_bytes = fixture.len - 1,
    }));
    for ([_]usize{ 138, 168, 190 }) |at| {
        var bytes = fixture;
        @memset(bytes[at..][0..8], 0xff);
        seal(&bytes);
        try fails(error.TooLarge, Trial.decodeInert(a, program, &bytes, .{}));
    }
    for ([_]p.run.context.Capacity{ .{ .frames = 0 }, .{ .values = 3 } }) |cap| {
        try fails(error.TooLarge, Trial.decodeInert(a, program, &fixture, .{ .capacity = cap }));
    }
    try equal(false, refusing.has_induced_failure);
}

test "an adjacent captured request is inertly valid but cannot replace the expected cut" {
    const program = try issue();
    defer program.deinit();
    var wrong = expected;
    wrong.runtime.digest[0] ^= 1;
    try fails(error.IdentityMismatch, Trial.restore(alloc, program, &fixture, wrong, .{}));
    wrong = expected;
    wrong.runtime.binding[0] ^= 1;
    try fails(error.IdentityMismatch, Trial.restore(alloc, program, &fixture, wrong, .{}));
    var renamed = fixture;
    renamed[146] ^= 1;
    seal(&renamed);
    try Trial.decodeInert(alloc, program, &renamed, .{});
    try fails(error.IdentityMismatch, Trial.restore(alloc, program, &renamed, expected, .{}));
    const first = try Trial.restore(alloc, program, &fixture, expected, .{});
    defer first.deinit();
    const branch = try first.trial().fork(alloc, true, capacity);
    defer branch.deinit();
    const trial = try capture(branch);
    const next = try trial.checkpoint(alloc, fixture.len + 3);
    defer next.deinit();
    try equal(expected.runtime, next.point.runtime);
    try Trial.decodeInert(alloc, program, next.bytes, .{});
    try fails(error.IdentityMismatch, Trial.restore(alloc, program, next.bytes, expected, .{}));
    try fails(error.IdentityMismatch, Trial.restore(alloc, program, &fixture, next.point, .{}));
    const second = try Trial.restore(alloc, program, next.bytes, next.point, .{});
    defer second.deinit();
    for ([_]bool{ false, true }) |reply| {
        const child = try second.trial().fork(alloc, reply, capacity);
        defer child.deinit();
        var fuel: usize = 16;
        try equal(Dialog.Progress{ .returned = !reply }, try child.pump(&fuel));
    }
}

test "§10.3 a failed trial restore leaves room for a smaller guest on a bounded arena" {
    const big = try closureGraph(true);
    defer big.deinit();
    const big_guest = try Dialog.start(alloc, big, true, &names, .{});
    defer big_guest.deinit();
    var fuel: usize = 129;
    const big_trial = try big_guest.capture((try big_guest.pump(&fuel)).request);
    const big_cut = try big_trial.checkpoint(alloc, 4096);
    defer big_cut.deinit();

    const program = try issue();
    defer program.deinit();
    var measured = std.testing.FailingAllocator.init(alloc, .{});
    const baseline = try Dialog.start(measured.allocator(), program, true, &names, capacity);
    baseline.deinit();

    var buf: [2048]u8 align(16) = undefined;
    const Link = @FieldType(std.heap.ArenaAllocator.State, "used_list");
    const header = @sizeOf(std.meta.Child(std.meta.Child(Link)));
    const end = std.mem.alignForward(usize, header + measured.allocated_bytes, 2);
    for ([_]bool{ false, true }) |reject| {
        var fixed = std.heap.FixedBufferAllocator.init(buf[0..end]);
        var table = fixed.allocator().vtable.*;
        table.resize = std.mem.Allocator.noResize;
        table.remap = std.mem.Allocator.noRemap;
        var arena = std.heap.ArenaAllocator.init(.{ .ptr = &fixed, .vtable = &table });
        defer arena.deinit();
        const a = arena.allocator();
        if (reject) {
            for (0..4) |_| {
                const err = Trial.restore(a, big, big_cut.bytes, big_cut.point, .{});
                try fails(error.OutOfMemory, err);
            }
        }
        const guest = try Dialog.start(a, program, true, &names, capacity);
        defer guest.deinit();
        _ = try capture(guest);
    }
}

test "§10.3 restoring a trial returns temporary space and the fixed buffer prefix" {
    const program = try issue();
    defer program.deinit();
    var measured = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const first = try Trial.restore(measured.allocator(), program, &fixture, expected, .{});
    first.deinit();
    try equal(false, measured.has_induced_failure);
    const peak = measured.allocated_bytes;
    var buf: [2048]u8 align(16) = undefined;
    for (0..16) |offset| {
        for ([_]usize{ peak - 1, peak }) |limit| {
            var fixed = std.heap.FixedBufferAllocator.init(buf[0 .. offset + limit]);
            const a = fixed.allocator();
            const prefix = try a.alloc(u8, offset);
            @memset(prefix, 78);
            if (limit == peak) {
                const baseline = try Dialog.start(a, program, true, &names, capacity);
                const end = fixed.end_index;
                baseline.deinit();
                const restored = try Trial.restore(a, program, &fixture, expected, .{});
                defer restored.deinit();
                try equal(end, fixed.end_index);
                const branch = try restored.trial().fork(alloc, true, capacity);
                defer branch.deinit();
                _ = try capture(branch);
            } else {
                try fails(error.OutOfMemory, Trial.restore(a, program, &fixture, expected, .{}));
            }
            try equal(offset, fixed.end_index);
            try std.testing.expect(std.mem.allEqual(u8, prefix, 78));
        }
    }
}

test "§10.3 restoring a heap trial shrinks shell workspace and bounds node caps before alloc" {
    const program = try closureGraph(true);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, true, &names, .{});
    defer guest.deinit();
    var fuel: usize = 129;
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    const cut = try trial.checkpoint(alloc, 4096);
    defer cut.deinit();

    var refusing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try fails(error.TooLarge, Trial.decodeInert(refusing.allocator(), program, cut.bytes, .{
        .capacity = .{ .closures = 127, .cells = 64 },
    }));
    try equal(false, refusing.has_induced_failure);

    var measured = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const probe = try Trial.restore(measured.allocator(), program, cut.bytes, cut.point, .{});
    probe.deinit();
    try equal(false, measured.has_induced_failure);
    const peak = measured.allocated_bytes;

    var buf: [16384]u8 align(16) = undefined;
    for (0..16) |offset| {
        for ([_]usize{ peak - 1, peak }) |limit| {
            var fixed = std.heap.FixedBufferAllocator.init(buf[0 .. offset + limit]);
            const a = fixed.allocator();
            const prefix = try a.alloc(u8, offset);
            @memset(prefix, 91);
            if (limit == peak) {
                const restored = try Trial.restore(a, program, cut.bytes, cut.point, .{});
                defer restored.deinit();
                try std.testing.expect(fixed.end_index < offset + peak);
                const copy = try restored.trial().checkpoint(alloc, cut.bytes.len);
                defer copy.deinit();
                try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);
            } else {
                try fails(error.OutOfMemory, Trial.restore(a, program, cut.bytes, cut.point, .{}));
            }
            try equal(offset, fixed.end_index);
            try std.testing.expect(std.mem.allEqual(u8, prefix, 91));
        }
    }
}

test "§10.3 a rejected checkpoint keeps room for a smaller guest on a bounded arena" {
    const many: [64]Dialog.Name = @splat(names[0]);
    const producer = try Checked.issueRuntime(alloc, .{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .operations = many.len,
        .blocks = &.{.{
            .signature = 0,
            .body = &.{
                .{ .fresh = 0 },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .read = 1 },
            },
            .result = 3,
        }},
    }, .{}, .{ .promise = "", .rules = "", .observations = "", .dependencies = "" }, 4096);
    defer producer.deinit();
    const parent = try Dialog.start(alloc, producer, true, &many, .{});
    defer parent.deinit();
    const trial = try capture(parent);

    const program = try issue();
    defer program.deinit();
    var measured = std.testing.FailingAllocator.init(alloc, .{});
    const baseline = try Dialog.start(measured.allocator(), program, true, &names, capacity);
    baseline.deinit();
    var buf: [2048]u8 align(16) = undefined;
    const Link = @FieldType(std.heap.ArenaAllocator.State, "used_list");
    const header = @sizeOf(std.meta.Child(std.meta.Child(Link)));
    const end = std.mem.alignForward(usize, header + measured.allocated_bytes, 2);
    for ([_]bool{ false, true }) |reject| {
        var fixed = std.heap.FixedBufferAllocator.init(buf[0..end]);
        var table = fixed.allocator().vtable.*;
        table.resize = std.mem.Allocator.noResize;
        table.remap = std.mem.Allocator.noRemap;
        var arena = std.heap.ArenaAllocator.init(.{ .ptr = &fixed, .vtable = &table });
        defer arena.deinit();
        const a = arena.allocator();
        if (reject) {
            for (0..4) |_| try fails(error.OutOfMemory, trial.checkpoint(a, 4096));
        }
        const guest = try Dialog.start(a, program, true, &names, capacity);
        defer guest.deinit();
        _ = try capture(guest);
    }
}

fn closureGraph(linked: bool) !*const Checked {
    var body: [129]p.data.context.calls.Op = undefined;
    for (body[0..128], 0..) |*op, i| {
        op.* = if (linked and i != 0)
            .{ .close = .{ .block = 2, .capture = i } }
        else
            .{ .close = .{ .block = 1 } };
    }
    body[128] = .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } };
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &body, .result = body.len },
            .{ .signature = 1, .body = &.{}, .result = 0 },
            .{ .signature = 1, .capture = .{ .function = 1 }, .body = &.{}, .result = 0 },
        },
    }, .{}, .{ .promise = "", .rules = "", .observations = "", .dependencies = "" }, 4096);
}

test "§10.3 checkpoint uses only the final bytes for linked and independent closures" {
    for ([_]bool{ true, false }) |linked| {
        const program = try closureGraph(linked);
        defer program.deinit();
        const guest = try Dialog.start(alloc, program, true, &names, .{});
        defer guest.deinit();
        var fuel: usize = 129;
        const trial = try guest.capture((try guest.pump(&fuel)).request);
        var once = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
        const cut = try trial.checkpoint(once.allocator(), 4096);
        defer cut.deinit();
        const len = cut.bytes.len;
        try equal(len, once.allocated_bytes);
        var refusing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
        try fails(error.TooLarge, trial.checkpoint(refusing.allocator(), len - 1));
        try equal(false, refusing.has_induced_failure);
        const restored = try Trial.restore(alloc, program, cut.bytes, cut.point, .{});
        defer restored.deinit();
        var buf: [4112]u8 align(16) = undefined;
        for (0..16) |offset| {
            var fixed = std.heap.FixedBufferAllocator.init(buf[0 .. offset + len]);
            const a = fixed.allocator();
            const prefix = try a.alloc(u8, offset);
            @memset(prefix, 83);
            const extra = try a.alloc(u8, 1);
            try fails(error.OutOfMemory, trial.checkpoint(a, len));
            try equal(offset + 1, fixed.end_index);
            a.free(extra);
            const copy = try restored.trial().checkpoint(a, len);
            try equal(offset + len, fixed.end_index);
            try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);
            copy.deinit();
            try equal(offset, fixed.end_index);
            try std.testing.expect(std.mem.allEqual(u8, prefix, 83));
        }
    }
}

fn issueSwitch() !*const Checked {
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .literal = false },
                .{ .close = .{ .block = 2, .capture = 2 } },
                .{ .close = .{ .block = 2, .capture = 0 } },
                .{ .handle = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 3,
                    .successors = .{ .first = 4, .count = 1 },
                } },
            }, .result = 5 },
            .{ .signature = 1, .body = &.{ .{ .perform = 0 }, .{ .perform = 1 } }, .result = 2 },
            .{ .signature = 0, .capture = .bit, .body = &.{
                .{ .request = .{
                    .site = 0,
                    .payload = 1,
                    .repeatable = true,
                    .successor_target = .performer,
                } },
                .{ .request = .{ .site = 0, .payload = 2, .repeatable = true } },
                .{ .xor_bits = .{ 2, 3 } },
                .{ .xor_bits = .{ 4, 1 } },
            }, .result = 5 },
        },
    }, .{}, .{
        .promise = "retain the active clause",
        .rules = "literal",
        .observations = "receiver and answer",
        .dependencies = "",
    }, 4096);
}

const Claims = struct {
    requests: [11]Dialog.Request = undefined,
    seen: usize = 0,
    receipts: [5]Dialog.Attachment = undefined,
    used: usize = 0,

    fn dispatch(self: *Claims, guest: *Dialog, payload: bool) !void {
        var fuel: usize = 64;
        const received = (try guest.pumpObserved(&fuel)).performed;
        try equal(2, received.block);
        try equal(payload, received.payload);
        for (self.receipts[0..self.used]) |old| try std.testing.expect(old != received.attachment);
        self.receipts[self.used] = received.attachment;
        self.used += 1;
    }

    fn ask(self: *Claims, guest: *Dialog, payload: bool) !Dialog.Request {
        var fuel: usize = 64;
        const request = (try guest.pumpObserved(&fuel)).request;
        try equal(names[0], request.name);
        try equal(payload, request.payload);
        try equal(.bit, request.reply_kind);
        for (self.requests[0..self.seen]) |old| {
            try std.testing.expect(old.occurrence != request.occurrence);
            try fails(error.WrongRequest, guest.reply(old, false, &fuel));
        }
        self.requests[self.seen] = request;
        self.seen += 1;
        return request;
    }

    fn finish(self: *Claims, trial: *const Trial, changed: bool) !void {
        const guest = try trial.fork(alloc, true, .{});
        defer guest.deinit();
        try self.dispatch(guest, false);
        var fuel: usize = 16;
        try equal(true, try guest.reply(try self.ask(guest, changed), true, &fuel));
        try equal(true, try guest.reply(try self.ask(guest, true), true, &fuel));
        try equal(Dialog.Event{ .returned = changed }, try guest.pumpObserved(&fuel));
    }
};

fn checkClauseEncoding(program: *const Checked, plain: []const u8, switched: []const u8) !void {
    const owner = 209;
    const origin = 268;
    const active_capture = 308;
    const original = digest("d0a750b5780b54f403965e4288981b7a68400edf2d8923c2f5ebc72971071587");
    try equal(376, plain.len);
    try equal(original, plain[16..48].*);
    try equal(3, plain[owner]);
    try equal(0, plain[origin]);
    var encoded: [380]u8 = undefined;
    @memcpy(encoded[0..origin], plain[0..origin]);
    encoded[owner] = 4;
    encoded[origin..][0..5].* = .{ 1, 3, 0, 0, 0 };
    @memcpy(encoded[origin + 5 ..], plain[origin + 1 ..]);
    seal(&encoded);
    try std.testing.expectEqualSlices(u8, &encoded, switched);
    try Trial.decodeInert(alloc, program, &encoded, .{});
    var omitted = plain[0..376].*;
    omitted[owner] = 4;
    seal(&omitted);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, &omitted, .{}));
    for ([_]usize{ owner, active_capture, origin + 1 }, [_]u8{ 3, 1, 1 }) |at, value| {
        var bad = encoded;
        bad[at] = value;
        seal(&bad);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, &bad, .{}));
    }
}

test "E1 a cold fork retains the active clause after changing the next receiver" {
    var claims: Claims = .{};
    var code: [4096]u8 = undefined;
    const saved = cold: {
        const program = try issueSwitch();
        defer program.deinit();
        const guest = try Dialog.start(alloc, program, true, &names, .{});
        defer guest.deinit();
        try claims.dispatch(guest, true);
        const trial = try guest.capture(try claims.ask(guest, false));
        const switched = try trial.forkUnder(alloc, true, 0, .{});
        defer switched.deinit();
        const changed = try switched.capture(try claims.ask(switched, true));
        try claims.finish(changed, true);
        const plain = try trial.fork(alloc, true, .{});
        defer plain.deinit();
        const original = try plain.capture(try claims.ask(plain, true));
        try claims.finish(original, false);
        const runtime = program.runtime().?;
        const image = code[0..runtime.bytes.len];
        @memcpy(image, runtime.bytes);
        const first = try original.checkpoint(alloc, 4096);
        errdefer first.deinit();
        const second = try changed.checkpoint(alloc, 4096);
        break :cold .{ .image = image, .cuts = .{ first, second } };
    };
    defer saved.cuts[0].deinit();
    defer saved.cuts[1].deinit();
    const identity = saved.cuts[0].point.runtime;
    try equal(identity, saved.cuts[1].point.runtime);
    const program = try p.check.context.admit(alloc, saved.image, identity, .{});
    defer program.deinit();
    @memset(&code, 0);
    try checkClauseEncoding(program, saved.cuts[0].bytes, saved.cuts[1].bytes);
    inline for (saved.cuts, 0..) |cut, i| {
        const wrong = saved.cuts[1 - i].point;
        try fails(error.IdentityMismatch, Trial.restore(alloc, program, cut.bytes, wrong, .{}));
        const restored = try Trial.restore(alloc, program, cut.bytes, cut.point, .{});
        defer restored.deinit();
        try claims.finish(restored.trial(), i == 1);
        const copy = try restored.trial().checkpoint(alloc, cut.bytes.len);
        defer copy.deinit();
        try equal(cut.point, copy.point);
        try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);
    }
    try equal(claims.requests.len, claims.seen);
    try equal(claims.receipts.len, claims.used);
}

fn issueInjection() !*const Checked {
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 6 } },
                .{ .handle = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successors = .{ .first = 2, .count = 1 },
                } },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 3 } },
                .{ .close = .{ .block = 5 } },
                .{ .handle = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successors = .{ .first = 3, .count = 1 },
                    .allow_shallow = true,
                } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{ .{ .perform = 0 }, .{ .perform = 1 } }, .result = 2 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 4 } },
                .{ .request = .{
                    .site = 0,
                    .payload = 0,
                    .repeatable = true,
                    .successor_target = .performer,
                    .computation = 1,
                } },
                .{ .request = .{
                    .site = 0,
                    .payload = 2,
                    .repeatable = true,
                    .successor_target = .performer,
                } },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .perform = 0 },
                .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
                .{ .perform = 2 },
                .{ .request = .{ .site = 0, .payload = 3, .repeatable = true } },
            }, .result = 4 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    }, .{}, .{
        .promise = "remove a handler during an injected reply",
        .rules = "literal",
        .observations = "receiver and remaining choices",
        .dependencies = "",
    }, 4096);
}

fn receiver(guest: *Dialog, block: usize, payload: bool) !void {
    var fuel: usize = 128;
    const receipt = (try guest.pumpObserved(&fuel)).performed;
    try equal(block, receipt.block);
    try equal(payload, receipt.payload);
}

fn removeInner(trial: *const Trial) !*Dialog {
    const guest = try trial.forkShallow(alloc, .{ .value = true }, .{});
    errdefer guest.deinit();
    try receiver(guest, 6, true);
    return guest;
}

fn keepInner(claims: *Claims, trial: *const Trial) !void {
    const active = try trial.fork(alloc, true, .{});
    defer active.deinit();
    try receiver(active, 5, true);
    var fuel: usize = 16;
    try equal(true, try active.reply(try claims.ask(active, true), true, &fuel));
    const clause = try active.capture(try claims.ask(active, true));
    const selected = try clause.forkUnder(alloc, false, 0, .{});
    defer selected.deinit();
    try receiver(selected, 5, false);
    try equal(Dialog.Event{ .returned = false }, try selected.pumpObserved(&fuel));
}

fn resumeInjection(claims: *Claims, trial: *const Trial, comptime stage: usize) !void {
    comptime std.debug.assert(stage <= 2);
    var branches: [2]?*Dialog = @splat(null);
    defer if (branches[0]) |guest| guest.deinit();
    defer if (branches[1]) |guest| guest.deinit();
    var current = trial;
    inline for (stage..2) |i| {
        if (i == 0) try keepInner(claims, current);
        const next = if (i == 0) try removeInner(current) else try current.fork(alloc, true, .{});
        branches[i] = next;
        current = try next.capture(try claims.ask(next, true));
    }
    try fails(error.NoSuccessor, current.forkUnder(alloc, false, 0, .{}));
    const body = try current.fork(alloc, false, .{});
    defer body.deinit();
    try receiver(body, 6, false);
    var fuel: usize = 16;
    try equal(Dialog.Event{ .returned = false }, try body.pumpObserved(&fuel));
}

fn checkInjection(program: *const Checked, bytes: []const u8, stage: usize) !void {
    const live = 310;
    const original_owner = 311;
    const entered = 316;
    const computed_owner = 374;
    try equal(@intFromBool(stage == 0), bytes[live]);
    try equal(1, bytes[original_owner]);
    try equal(2, bytes[entered]);
    try Trial.decodeInert(alloc, program, bytes, .{ .max_link_steps = 2 });
    try fails(error.TooLarge, Trial.decodeInert(alloc, program, bytes, .{ .max_link_steps = 1 }));
    var buffer: [1024]u8 = undefined;
    const altered = buffer[0..bytes.len];
    for ([_]usize{ original_owner, computed_owner }) |at| {
        if (at == computed_owner) {
            if (stage == 2) continue;
            try equal(@intFromBool(stage == 0), bytes[computed_owner]);
        }
        @memcpy(altered, bytes);
        altered[at] ^= 1;
        seal(altered);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, altered, .{}));
    }
}

test "E1 a cold injected reply can remove its handler without redirecting the old clause" {
    var claims: Claims = .{};
    var code: [4096]u8 = undefined;
    const saved = cold: {
        const program = try issueInjection();
        defer program.deinit();
        const guest = try Dialog.start(alloc, program, true, &names, .{});
        defer guest.deinit();
        try receiver(guest, 3, true);
        const start = try guest.capture(try claims.ask(guest, true));
        const ambient = try start.forkWith(alloc, true, null, .{});
        defer ambient.deinit();
        try receiver(ambient, 6, true);
        const injected = try start.forkWith(alloc, true, 0, .{});
        defer injected.deinit();
        try receiver(injected, 5, true);
        const active = try injected.capture(try claims.ask(injected, true));
        try keepInner(&claims, active);
        const removed = try removeInner(active);
        defer removed.deinit();
        const outside = try removed.capture(try claims.ask(removed, true));
        const back = try outside.fork(alloc, true, .{});
        defer back.deinit();
        const clause = try back.capture(try claims.ask(back, true));
        try resumeInjection(&claims, clause, 2);
        const runtime = program.runtime().?;
        const image = code[0..runtime.bytes.len];
        @memcpy(image, runtime.bytes);
        const first = try active.checkpoint(alloc, 4096);
        errdefer first.deinit();
        const second = try outside.checkpoint(alloc, 4096);
        errdefer second.deinit();
        const third = try clause.checkpoint(alloc, 4096);
        break :cold .{ .image = image, .cuts = .{ first, second, third } };
    };
    defer inline for (saved.cuts) |cut| cut.deinit();
    const program = try p.check.context.admit(alloc, saved.image, saved.cuts[0].point.runtime, .{});
    defer program.deinit();
    @memset(&code, 0);
    inline for (saved.cuts, 0..) |cut, i| {
        try checkInjection(program, cut.bytes, i);
        const restored = try Trial.restore(alloc, program, cut.bytes, cut.point, .{});
        defer restored.deinit();
        try resumeInjection(&claims, restored.trial(), i);
        const copy = try restored.trial().checkpoint(alloc, cut.bytes.len);
        defer copy.deinit();
        try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);
    }
    try equal(claims.requests.len, claims.seen);
}

fn issueWideBlock() !*const Checked {
    var body: [197]p.data.context.calls.Op = undefined;
    body[0] = .{ .literal = true };
    body[1] = .{ .byte = 42 };
    for (body[2..194]) |*op| op.* = .{ .literal = false };
    body[194] = .{ .copy = 2 };
    body[195] = .{ .bit_at = .{ .value = 195, .index = 1 } };
    body[196] = .{ .request = .{ .site = 0, .payload = 196, .repeatable = true } };
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{ .signature = 0, .body = &body, .result = 197 }},
    }, .{}, .{
        .promise = "distant slots past 192",
        .rules = "literal",
        .observations = "byte copy and bit",
        .dependencies = "",
    }, 4096);
}

test "SlotCursor preserves distant slot sorts past 192 ops during trial cut decode and restore" {
    const program = try issueWideBlock();
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, true, &names, .{});
    defer guest.deinit();
    var fuel: usize = 256;
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    const cut = try trial.checkpoint(alloc, 4096);
    defer cut.deinit();

    try Trial.decodeInert(alloc, program, cut.bytes, .{});
    const restored = try Trial.restore(alloc, program, cut.bytes, cut.point, .{});
    defer restored.deinit();
    const copy = try restored.trial().checkpoint(alloc, cut.bytes.len);
    defer copy.deinit();
    try std.testing.expectEqualSlices(u8, cut.bytes, copy.bytes);

    var bad = try alloc.dupe(u8, cut.bytes);
    defer alloc.free(bad);
    const last_byte_slot = bad.len - 29 - 6;
    try equal(@as(u16, 3), std.mem.readInt(u16, bad[last_byte_slot..][0..2], .little));
    std.mem.writeInt(u16, bad[last_byte_slot..][0..2], 2, .little);
    bad[last_byte_slot + 2] = 1;
    seal(bad);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, bad, .{}));
}

test "materialize resets Graph counters on reuse" {
    const program = try closureGraph(true);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, true, &names, .{});
    defer guest.deinit();
    var fuel: usize = 129;
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    const cut = try trial.checkpoint(alloc, 4096);
    defer cut.deinit();

    const tc = p.check.context.trial_cut;
    const prepared = try tc.prepare(program, cut.bytes, cut.point, .{});
    var frames: [1]tc.Frame = undefined;
    var values: [130]tc.Value = undefined;
    var closures: [128]tc.Closure = undefined;
    var shells: [128]tc.Shell = undefined;
    var graph: tc.Graph = .{
        .program = program,
        .frames = &frames,
        .values = &values,
        .closures = &closures,
        .cells = &.{},
        .records = &.{},
        .depth = 99,
        .functions = 200,
        .locations = 50,
        .stored = 17,
    };
    try tc.materialize(prepared, &graph, &shells);
    try equal(@as(usize, 1), graph.depth);
    try equal(@as(usize, 128), graph.functions);
    try equal(@as(usize, 0), graph.locations);
    try equal(@as(usize, 0), graph.stored);
}

fn issueLasso() !*const Checked {
    const self_loop = p.data.context.calls.Block{
        .signature = 0,
        .body = &.{},
        .result = 0,
        .branch = .{ .when = 0, .target = 4 },
    };
    var blocks: [32]p.data.context.calls.Block = undefined;
    blocks[0] = .{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .close = .{ .block = 2 } },
        .{ .close = .{ .block = 3 } },
        .{ .handle = .{
            .body = 1,
            .argument = 0,
            .clause = 2,
            .on_return = 3,
            .allow_shallow = true,
        } },
    }, .result = 4 };
    blocks[1] = .{ .signature = 0, .body = &.{
        .{ .request = .{ .site = 0, .payload = 0 } },
        .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
    }, .result = 2 };
    blocks[2] = .{ .signature = 0, .body = &.{}, .result = 0 };
    blocks[3] = self_loop;
    blocks[4] = self_loop;
    for (blocks[5..]) |*b| b.* = .{ .signature = 0, .body = &.{}, .result = 0 };
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &blocks,
    }, .{}, .{
        .promise = "lasso cycle detection",
        .rules = "literal",
        .observations = "bounded link steps",
        .dependencies = "",
    }, 8192);
}

test "follows detects lasso cycles in reachable steps independent of total block count" {
    const program = try issueLasso();
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, false, &names, .{});
    defer guest.deinit();
    var fuel: usize = 64;
    const first = (try guest.pump(&fuel)).request;
    try std.testing.expect(try guest.replyShallow(first, .{ .value = true }, &fuel));
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    const cut = try trial.checkpoint(alloc, 4096);
    defer cut.deinit();

    // on_return path 3 -> 4 -> 4 has 2 reachable blocks while program has 32 blocks.
    try Trial.decodeInert(alloc, program, cut.bytes, .{ .max_link_steps = 2 });
    const over = Trial.decodeInert(alloc, program, cut.bytes, .{ .max_link_steps = 1 });
    try fails(error.TooLarge, over);
}

fn issueForgedRemovedScope() !*const Checked {
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .requests = true, .performs = true },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 5 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 3 } },
                .{ .close = .{ .block = 4 } },
                .{ .handle = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successors = .{ .first = 3, .count = 1 },
                    .allow_shallow = true,
                } },
            }, .result = 4 },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 6 } },
                .{ .request = .{
                    .site = 0,
                    .payload = 0,
                    .repeatable = true,
                    .successor_target = .performer,
                    .computation = 1,
                } },
                .{ .perform = 0 },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
            }, .result = 4 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .body = &.{}, .result = 0 },
        },
    }, .{}, .{
        .promise = "removed shallow handler scope",
        .rules = "literal",
        .observations = "outer dispatch isolation",
        .dependencies = "",
    }, 4096);
}

fn forgeRemovedScopeCut(program: *const Checked) ![]u8 {
    const rt = program.runtime().?.identity;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    var w: wire.Writer = .{ .out = &buf.writer };
    try buf.writer.splatByteAll(0, wire.header_size);
    try w.prefix(rt.binding, rt.digest, 0, &names, 7, 0, 2, 5);
    // Frame 0: entry at H0 (handle, owner=null, clause=2, att=1)
    try w.frameHeader(0, 2, .{ .handle = .{
        .owner = null,
        .clause = @fromBackingInt(2),
        .attachment = 1,
    } }, 3);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 1 });
    try w.value(.{ .function = 2 });
    // Frame 1: B0 at H1 (handle, owner=0, clause=3 (S1), att=2)
    try w.frameHeader(1, 3, .{ .handle = .{
        .owner = 0,
        .clause = @fromBackingInt(3),
        .attachment = 2,
    } }, 4);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 3 });
    try w.value(.{ .function = 4 });
    try w.value(.{ .function = 5 });
    // Frame 2: B1 at perform(0) (live=false, owner=1, entered=C1 (slot 2))
    try w.frameHeader(2, 0, .{ .perform = .{
        .live = false,
        .owner = 1,
        .entered = @fromBackingInt(2),
    } }, 1);
    try w.value(.{ .bit = true });
    // Frame 3: C1 at pc=2 (perform) FORGED live=false, owner=1, entered=C1 (slot 2)
    try w.frameHeader(3, 2, .{ .perform = .{
        .live = false,
        .owner = 1,
        .entered = @fromBackingInt(2),
    } }, 3);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 6 });
    try w.value(.{ .bit = true });
    // Frame 4: C1 at pc=3 (repeatable request)
    try w.frameHeader(3, 3, .{ .plain = .{ .owner = 0 } }, 4);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 6 });
    try w.value(.{ .bit = true });
    try w.value(.{ .bit = true });
    for ([_]struct { sig: usize, blk: usize }{
        .{ .sig = 1, .blk = 1 },
        .{ .sig = 0, .blk = 5 },
        .{ .sig = 1, .blk = 2 },
        .{ .sig = 1, .blk = 3 },
        .{ .sig = 0, .blk = 4 },
        .{ .sig = 1, .blk = 6 },
    }) |c| try w.closureHeader(c.sig, c.blk, false);
    try w.tail(0, true);
    const out = try buf.toOwnedSlice();
    out[0..16].* = p.data.envelope.prefix(.guest_cut, out.len - wire.header_size);
    seal(out);
    return out;
}

test "linked rejects forged !live perform outside a removed shallow handler scope" {
    const program = try issueForgedRemovedScope();
    defer program.deinit();
    const forged = try forgeRemovedScopeCut(program);
    defer alloc.free(forged);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, forged, .{}));
}

fn issueCouldSelectLasso() !*const Checked {
    var filler_body: [64]p.data.context.calls.Op = @splat(.{ .literal = false });
    var blocks: [32]p.data.context.calls.Block = undefined;
    blocks[0] = .{ .signature = 0, .body = &.{
        .{ .close = .{ .block = 1 } },
        .{ .close = .{ .block = 2 } },
        .{ .close = .{ .block = 3 } },
        .{ .handle = .{
            .body = 1,
            .argument = 0,
            .clause = 2,
            .successors = .{ .first = 3, .count = 1 },
        } },
    }, .result = 4 };
    blocks[1] = .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 };
    blocks[2] = .{
        .signature = 0,
        .body = &.{.{ .request = .{ .site = 0, .payload = 0, .repeatable = true } }},
        .result = 1,
        .branch = .{ .when = 0, .target = 4 },
    };
    blocks[3] = .{ .signature = 0, .body = &.{}, .result = 0 };
    blocks[4] = .{
        .signature = 0,
        .body = &filler_body,
        .result = 0,
        .branch = .{ .when = 0, .target = 4 },
    };
    for (blocks[5..]) |*b| b.* = .{ .signature = 0, .body = &.{}, .result = 0 };
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit, .performs = true },
        },
        .blocks = &blocks,
    }, .{}, .{
        .promise = "couldSelect lasso cycle",
        .rules = "literal",
        .observations = "malformed before link limit",
        .dependencies = "",
    }, 8192);
}

test "couldSelect detects non-returning lasso cycles as Malformed within reachable steps" {
    const program = try issueCouldSelectLasso();
    defer program.deinit();
    const rt = program.runtime().?.identity;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    var w: wire.Writer = .{ .out = &buf.writer };
    try buf.writer.splatByteAll(0, wire.header_size);
    try w.prefix(rt.binding, rt.digest, 0, &names, 4, 0, 1, 3);
    try w.frameHeader(0, 3, .{ .handle = .{
        .owner = null,
        .clause = @fromBackingInt(3),
        .attachment = 1,
    } }, 4);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 1 });
    try w.value(.{ .function = 2 });
    try w.value(.{ .function = 3 });
    try w.frameHeader(1, 0, .{ .perform = .{
        .live = true,
        .owner = 0,
        .entered = @fromBackingInt(2),
    } }, 1);
    try w.value(.{ .bit = true });
    try w.frameHeader(2, 0, .{ .plain = .{ .owner = null } }, 1);
    try w.value(.{ .bit = true });
    for ([_]struct { sig: usize, blk: usize }{
        .{ .sig = 1, .blk = 1 },
        .{ .sig = 0, .blk = 2 },
        .{ .sig = 0, .blk = 3 },
    }) |c| try w.closureHeader(c.sig, c.blk, false);
    try w.tail(0, true);
    const bytes = try buf.toOwnedSlice();
    defer alloc.free(bytes);
    bytes[0..16].* = p.data.envelope.prefix(.guest_cut, bytes.len - wire.header_size);
    seal(bytes);

    // Block 4 has 64 ops and self-loops; 32 * 65 = 2080 without Brent, <= 70 with Brent.
    try fails(error.Malformed, Trial.decodeInert(alloc, program, bytes, .{ .max_link_steps = 80 }));
}

fn issuePureClosures() !*const Checked {
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .bit },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 1, .capture = 1 } },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .call = .{ 2, 3 } },
            }, .result = 4 },
            .{
                .signature = 1,
                .capture = .{ .function = 1 },
                .body = &.{.{ .call = .{ 1, 0 } }},
                .result = 2,
            },
            .{ .signature = 1, .body = &.{}, .result = 0 },
        },
    }, .{}, .{
        .promise = "acyclic pure closures",
        .rules = "literal",
        .observations = "reject closure cycles",
        .dependencies = "",
    }, 4096);
}

fn buildClosureCycle(program: *const Checked, mutual: bool) ![]u8 {
    const rt = program.runtime().?.identity;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    var w: wire.Writer = .{ .out = &buf.writer };
    try buf.writer.splatByteAll(0, wire.header_size);
    const nodes: usize = if (mutual) 3 else 2;
    try w.prefix(rt.binding, rt.digest, 0, &names, nodes, 0, 0, 1);
    try w.frameHeader(0, 2, .{ .plain = .{ .owner = null } }, 3);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 1 });
    try w.value(.{ .function = if (mutual) 2 else 1 });
    try w.closureHeader(1, 1, true);
    try w.value(.{ .function = if (mutual) 2 else 1 });
    if (mutual) {
        try w.closureHeader(1, 1, true);
        try w.value(.{ .function = 1 });
    }
    try w.tail(0, true);
    const bytes = try buf.toOwnedSlice();
    bytes[0..16].* = p.data.envelope.prefix(.guest_cut, bytes.len - wire.header_size);
    seal(bytes);
    return bytes;
}

test "decodeInert rejects pure closure-only self and mutual cycles without binding cells" {
    const program = try issuePureClosures();
    defer program.deinit();
    for ([_]bool{ false, true }) |mutual| {
        const forged = try buildClosureCycle(program, mutual);
        defer alloc.free(forged);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, forged, .{}));
    }
}

fn forgeReenteredInitialClause(program: *const Checked, live: bool) ![]u8 {
    const rt = program.runtime().?.identity;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    var w: wire.Writer = .{ .out = &buf.writer };
    try buf.writer.splatByteAll(0, wire.header_size);
    try w.prefix(rt.binding, rt.digest, 0, &names, 7, 0, 2, 6);
    try w.frameHeader(0, 2, .{ .handle = .{
        .owner = null,
        .clause = @fromBackingInt(2),
        .attachment = 1,
    } }, 3);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 1 });
    try w.value(.{ .function = 2 });
    try w.frameHeader(1, 3, .{ .handle = .{
        .owner = 0,
        .clause = @fromBackingInt(3),
        .attachment = 2,
    } }, 4);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 3 });
    try w.value(.{ .function = 4 });
    try w.value(.{ .function = 5 });
    try w.frameHeader(2, 0, .{ .perform = .{
        .live = live,
        .owner = 1,
        .entered = @fromBackingInt(2),
    } }, 1);
    try w.value(.{ .bit = true });
    try w.frameHeader(3, 1, .{ .plain = .{ .owner = 0 } }, 2);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 6 });
    try w.frameHeader(4, 0, .{ .perform = .{
        .live = live,
        .owner = 1,
        .entered = @fromBackingInt(2),
    } }, 1);
    try w.value(.{ .bit = true });
    try w.frameHeader(3, 2, .{ .plain = .{ .owner = 0 } }, 3);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 6 });
    try w.value(.{ .bit = true });
    for ([_]struct { sig: usize, blk: usize }{
        .{ .sig = 1, .blk = 1 },
        .{ .sig = 0, .blk = 6 },
        .{ .sig = 1, .blk = 2 },
        .{ .sig = 1, .blk = 3 },
        .{ .sig = 0, .blk = 5 },
        .{ .sig = 1, .blk = 4 },
    }) |c| try w.closureHeader(c.sig, c.blk, false);
    try w.tail(0, true);
    const bytes = try buf.toOwnedSlice();
    bytes[0..16].* = p.data.envelope.prefix(.guest_cut, bytes.len - wire.header_size);
    seal(bytes);
    return bytes;
}

test "bindFrame rejects nested performs spoofing a retired non-offered initial clause" {
    const program = try issueInjection();
    defer program.deinit();
    for ([_]bool{ true, false }) |live| {
        const forged = try forgeReenteredInitialClause(program, live);
        defer alloc.free(forged);
        try fails(error.Malformed, Trial.decodeInert(alloc, program, forged, .{}));
    }
}

test "E1 a bare recapture drops the previous successor" {
    const program = try Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 3 } },
                .{ .interpret = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successor = 3,
                    .on_return = 3,
                    .on_successor = 3,
                    .on_bare = 2,
                } },
            }, .result = 4 },
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
                .{ .request = .{ .site = 0, .payload = 2, .repeatable = true } },
            }, .result = 3 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 0, .body = &.{.{ .negate = 0 }}, .result = 1 },
        },
    }, .{}, .{
        .promise = "change interpretation twice",
        .rules = "literal",
        .observations = "return path",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    const original = try Dialog.start(alloc, program, true, &names, .{});
    defer original.deinit();
    var claims: Claims = .{};
    const start = try original.capture(try claims.ask(original, true));
    const next = try start.forkUnder(alloc, true, 0, .{});
    defer next.deinit();
    const selected = try next.capture(try claims.ask(next, true));
    for ([_]bool{ false, true }) |bare| {
        const branch = if (bare)
            try selected.forkShallow(alloc, .{ .value = true }, .{})
        else
            try selected.fork(alloc, true, .{});
        defer branch.deinit();
        const held = try branch.capture(try claims.ask(branch, true));
        const cut = try held.checkpoint(alloc, 4096);
        defer cut.deinit();
        const cold = try Trial.restore(alloc, program, cut.bytes, cut.point, .{});
        defer cold.deinit();
        for ([_]*const Trial{ held, cold.trial() }) |trial| {
            const end = try trial.fork(alloc, true, .{});
            defer end.deinit();
            var fuel: usize = 64;
            try equal(Dialog.Progress{ .returned = bare }, try end.pump(&fuel));
        }
    }
}

fn issueInterpretNested() !*const Checked {
    const S = p.data.context.calls.Signature;
    const req_sig = S{ .input = .bit, .output = .bit, .requests = true };
    const both_sig = S{ .input = .bit, .output = .bit, .requests = true, .performs = true };
    return Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{ req_sig, both_sig },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .close = .{ .block = 6 } },
                .{ .handle = .{ .body = 1, .argument = 0, .clause = 2 } },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } },
                .{ .close = .{ .block = 3 } },
                .{ .close = .{ .block = 5 } },
                .{ .close = .{ .block = 6 } },
                .{ .interpret = .{
                    .body = 1,
                    .argument = 0,
                    .clause = 2,
                    .successor = 3,
                    .on_return = 4,
                    .on_bare = 4,
                    .on_successor = 4,
                } },
            }, .result = 5 },
            .{ .signature = 1, .body = &.{.{ .perform = 0 }}, .result = 1 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 4 } },
                .{ .request = .{
                    .site = 0,
                    .payload = 0,
                    .repeatable = true,
                    .successor_target = .performer,
                    .computation = 1,
                } },
            }, .result = 2 },
            .{ .signature = 1, .body = &.{
                .{ .perform = 0 },
                .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
            }, .result = 2 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 7 } },
                .{ .request = .{
                    .site = 0,
                    .payload = 0,
                    .repeatable = true,
                    .successor_target = .performer,
                    .computation = 1,
                } },
            }, .result = 2 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
            .{ .signature = 1, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
                .{ .request = .{ .site = 0, .payload = 1, .repeatable = true } },
            }, .result = 2 },
        },
    }, .{}, .{
        .promise = "nested perform under bare interpret",
        .rules = "literal",
        .observations = "return",
        .dependencies = "",
    }, 4096);
}

test "interpret allows nested successor perform across bare shallow recapture" {
    const nested = try issueInterpretNested();
    defer nested.deinit();
    var fuel: usize = 64;
    const g2 = try Dialog.start(alloc, nested, true, &names, .{});
    defer g2.deinit();
    try equal(@as(usize, 3), (try g2.pumpObserved(&fuel)).performed.block);
    const t1 = try g2.capture((try g2.pump(&fuel)).request);
    const b1 = try t1.forkWith(alloc, true, 0, .{});
    defer b1.deinit();
    fuel = 64;
    try equal(@as(usize, 5), (try b1.pumpObserved(&fuel)).performed.block);
    const t2 = try b1.capture((try b1.pump(&fuel)).request);
    const b2 = try t2.forkWith(alloc, true, 0, .{});
    defer b2.deinit();
    fuel = 64;
    const t3 = try b2.capture((try b2.pump(&fuel)).request);
    const b3 = try t3.forkShallow(alloc, .{ .value = true }, .{});
    defer b3.deinit();
    fuel = 64;
    const t4 = try b3.capture((try b3.pump(&fuel)).request);
    const cut = try t4.checkpoint(alloc, 4096);
    defer cut.deinit();
    const cold = try Trial.restore(alloc, nested, cut.bytes, cut.point, .{});
    defer cold.deinit();
    const end = try cold.trial().fork(alloc, true, .{});
    defer end.deinit();
    fuel = 64;
    const next_req = (try end.pump(&fuel)).request;
    try std.testing.expect(try end.reply(next_req, true, &fuel));
    try equal(Dialog.Progress{ .returned = true }, try end.pump(&fuel));
}

fn forgeInterpretConvertingPerform(program: *const Checked) ![]u8 {
    const runtime = program.runtime().?.identity;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    try buf.writer.splatByteAll(0, wire.header_size);
    const w = wire.Writer{ .out = &buf.writer };
    try w.prefix(runtime.binding, runtime.digest, 0, &names, 7, 0, 2, 4);
    try w.frameHeader(0, 2, .{ .handle = .{
        .owner = null,
        .clause = @fromBackingInt(2),
        .attachment = 1,
    } }, 3);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 1 });
    try w.value(.{ .function = 2 });
    try w.frameHeader(1, 4, .{ .interpret = .{
        .owner = 0,
        .clause = @fromBackingInt(2),
        .attachment = 2,
        .route = .deep,
        .converting = true,
    } }, 5);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 3 });
    try w.value(.{ .function = 4 });
    try w.value(.{ .function = 5 });
    try w.value(.{ .function = 6 });
    try w.frameHeader(2, 0, .{ .perform = .{ .live = true, .owner = 1, .entered = null } }, 1);
    try w.value(.{ .bit = true });
    try w.frameHeader(3, 1, .{ .plain = .{ .owner = 0 } }, 2);
    try w.value(.{ .bit = true });
    try w.value(.{ .function = 6 });
    for ([_]struct { sig: usize, blk: usize }{
        .{ .sig = 1, .blk = 1 },
        .{ .sig = 0, .blk = 6 },
        .{ .sig = 1, .blk = 2 },
        .{ .sig = 1, .blk = 3 },
        .{ .sig = 1, .blk = 5 },
        .{ .sig = 0, .blk = 6 },
    }) |c| try w.closureHeader(c.sig, c.blk, false);
    try w.tail(0, true);
    const forged = try buf.toOwnedSlice();
    forged[0..16].* = p.data.envelope.prefix(.guest_cut, forged.len - wire.header_size);
    seal(forged);
    return forged;
}

test "interpret rejects forged converting perform, bad route tag, and missing runtime" {
    const plain = try Checked.admit(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{
            .signature = 0,
            .body = &.{.{ .request = .{ .site = 0, .payload = 0, .repeatable = true } }},
            .result = 1,
        }},
    }, .{});
    defer plain.deinit();
    const guest = try Dialog.start(alloc, plain, true, &names, .{});
    defer guest.deinit();
    var fuel: usize = 8;
    const trial = try guest.capture((try guest.pump(&fuel)).request);
    try fails(error.NoRuntime, trial.checkpoint(alloc, 4096));

    const program = try issueInterpretNested();
    defer program.deinit();
    const forged = try forgeInterpretConvertingPerform(program);
    defer alloc.free(forged);
    try fails(error.Malformed, Trial.decodeInert(alloc, program, forged, .{}));
    try fails(error.NoRuntime, Trial.decodeInert(alloc, plain, forged, .{}));
    const route_off = std.mem.indexOf(
        u8,
        forged,
        &.{ 4, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1 },
    ) orelse return error.MissingInterpretFrame;
    forged[route_off + 19] = 9;
    seal(forged);
    try fails(error.Unsupported, Trial.decodeInert(alloc, program, forged, .{}));
}

test "nested child trials require their parent before checkpointing" {
    const program = try Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .nested = 1 } },
            }, .result = 1 },
            .{ .signature = 0, .body = &.{
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
            }, .result = 1 },
        },
    }, .{}, .{
        .promise = "nested child checkpoint guard",
        .rules = "literal",
        .observations = "return",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    const parent = try Dialog.start(alloc, program, true, &names, .{});
    defer parent.deinit();
    var fuel: usize = 8;
    const req = (try parent.pump(&fuel)).request;
    const child = try parent.beginNested(req, alloc, .{});
    defer child.deinit();
    const child_req = (try child.pump(&fuel)).request;
    const child_trial = try child.capture(child_req);
    try fails(error.ParentRequired, child_trial.checkpoint(alloc, 4096));
}

test "prepare rejects record and name nodes when program.usesRecords() is false" {
    const program = try Checked.issueRuntime(alloc, .{
        .operations = 1,
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true },
            .{ .input = .bit, .output = .names },
        },
        .blocks = &.{
            .{ .signature = 0, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .call = .{ 1, 0 } },
                .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
            }, .result = 3 },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 1 } },
                .{ .call = .{ 1, 0 } },
            }, .result = 2 },
        },
    }, .{}, .{
        .promise = "uninhabitable names return",
        .rules = "literal",
        .observations = "return",
        .dependencies = "",
    }, 4096);
    defer program.deinit();
    try std.testing.expect(!program.usesRecords());
    const runtime = program.runtime().?.identity;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    try buf.writer.splatByteAll(0, wire.header_size);
    const w = wire.Writer{ .out = &buf.writer };
    try w.prefix(runtime.binding, runtime.digest, 0, &names, 3, 0, 0, 1);
    try w.frameHeader(0, 2, .{ .plain = .{ .owner = null } }, 3);
    try w.value(.{ .bit = false });
    try w.value(.{ .function = 1 });
    try w.value(.{ .names = 2 });
    try w.closureHeader(1, 1, false);
    try w.namesNode(1, 2);
    try w.tail(0, false);
    const forged = try buf.toOwnedSlice();
    defer alloc.free(forged);
    forged[0..16].* = p.data.envelope.prefix(.guest_cut, forged.len - wire.header_size);
    seal(forged);
    const point: Trial.ExpectedPoint = .{ .runtime = runtime, .cut = forged[16..48].* };
    const no_alloc = std.testing.failing_allocator;
    try fails(error.Malformed, Trial.decodeInert(no_alloc, program, forged, .{}));
    try fails(error.Malformed, Trial.restore(no_alloc, program, forged, point, .{}));
}

const Cursor = p.run.context.Cursor;
const command = Cursor.Input{
    .identity = 43,
    .answer = false,
    .capacity = .{ .frames = 1, .values = 4, .closures = 0, .cells = 0, .records = 0 },
    .initial_epoch = 7,
};
const engine_bytes = 508;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedOutputPath;
    const a = init.gpa;
    const program = try issueWith(a);
    defer program.deinit();
    const guest = try Dialog.start(a, program, true, &names, capacity);
    defer guest.deinit();
    const cut = try (try capture(guest)).checkpoint(a, fixture.len);
    defer cut.deinit();
    try equal(expected, cut.point);
    const run = try Cursor.begin(a, program, cut.bytes, cut.point, command, .{});
    defer run.deinit();
    var fuel: usize = 2;
    try equal(Dialog.Event.paused, try run.pump(&fuel));
    const image = try run.checkpoint(a, engine_bytes);
    defer image.deinit();
    const reference = engineFixture();
    try std.testing.expectEqualSlices(u8, &reference, image.bytes);
    var output = try std.Io.Dir.cwd().createFileAtomic(init.io, args[1], .{ .replace = true });
    defer output.deinit(init.io);
    try output.file.writeStreamingAll(init.io, program.runtime().?.bytes);
    try output.file.writeStreamingAll(init.io, image.bytes);
    try output.replace(init.io);
}

fn startCursor(a: std.mem.Allocator, program: *const Checked, n: usize) !Cursor.Snapshot {
    const run = try Cursor.begin(a, program, &fixture, expected, command, .{});
    errdefer run.deinit();
    var fuel = n;
    try equal(Dialog.Event.paused, try run.pump(&fuel));
    try equal(0, fuel);
    const saved = try run.checkpoint(alloc, engine_bytes);
    run.deinit();
    return saved;
}

fn roundTripCursor(a: std.mem.Allocator, program: *const Checked) !void {
    const saved = try startCursor(a, program, 2);
    defer saved.deinit();
    try equal(engine_bytes, saved.bytes.len);
    try equal(2, saved.point.endpoint.steps);
    try equal(9, saved.point.endpoint.epoch);
    const restored = try Cursor.restore(a, program, saved.bytes, saved.point, .{});
    defer restored.deinit();
    try fails(error.NoBoundary, restored.continuation());
    const again = try restored.checkpoint(a, engine_bytes);
    defer again.deinit();
    try std.testing.expectEqualSlices(u8, saved.bytes, again.bytes);
    var fuel: usize = 20;
    const request = (try restored.pump(&fuel)).request;
    try equal(17, fuel);
    try equal(true, request.payload);
    try equal(names[0], request.name);
    try fails(error.Finished, restored.pump(&fuel));
    try fails(error.Finished, restored.checkpoint(a, engine_bytes));
    const dialog = try restored.continuation();
    try fails(error.NoBoundary, restored.continuation());
    try std.testing.expect(try dialog.reply(request, true, &fuel));
    try equal(true, (try dialog.pump(&fuel)).returned);
}

test "§10.2 a bit reply resumes its private copy at the exact step" {
    const program = try issue();
    defer program.deinit();
    try std.testing.checkAllAllocationFailures(alloc, roundTripCursor, .{program});
    var bytes: [32768]u8 align(16) = undefined;
    for (1..9) |offset| {
        var space = std.heap.FixedBufferAllocator.init(&bytes);
        space.end_index = offset;
        try roundTripCursor(space.allocator(), program);
        try equal(offset, space.end_index);
    }
    for (0..5) |pause| {
        const first = try startCursor(alloc, program, pause);
        defer first.deinit();
        const other = try startCursor(alloc, program, (pause + 1) % 5);
        defer other.deinit();
        try Cursor.decodeInert(alloc, program, other.bytes, .{});
        try fails(error.IdentityMismatch, Cursor.restore(
            std.testing.failing_allocator,
            program,
            other.bytes,
            first.point,
            .{},
        ));
        const resumed = try Cursor.restore(alloc, program, first.bytes, first.point, .{});
        defer resumed.deinit();
        var zero: usize = 0;
        try equal(Dialog.Event.paused, try resumed.pump(&zero));
        var fuel: usize = 9;
        const reply = (try resumed.pump(&fuel)).request;
        try equal(4 + pause, fuel);
        try equal(names[0], reply.name);
    }
}

fn le(comptime n: u8) [8]u8 {
    return .{ n, 0, 0, 0, 0, 0, 0, 0 };
}

fn resealEngine(bytes: []u8) void {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(bytes[0..16]);
    hash.update(bytes[48..]);
    hash.final(bytes[16..48]);
}

fn engineFixture() [engine_bytes]u8 {
    const pre = "PRAX".* ++ [_]u8{ 1, 0, 6, 0, 204, 1, 0, 0, 0, 0, 0, 0 };
    const profile = [_]u8{ 2, 0 } ++ expected.runtime.binding;
    const runtime = [_]u8{ 11, 0, 1, 0, 2, 0 } ++ expected.runtime.digest;
    const engine_id = digest("6cac96ffa642341ea668503481309c42d8165094f7cd972968d69afaafd90c94");
    const engine = [_]u8{ 24, 0, 1, 0, 2, 0 } ++ engine_id;
    const input = [_]u8{ 1, 0 } ++ le(43) ++ [_]u8{0};
    const cap = le(1) ++ le(4) ++ le(0) ++ le(0) ++ le(0) ++ le(0);
    const suffix = le(7) ++ [_]u8{ 1, 0 } ++ le(2) ++ le(9) ++ le(0);
    var buffer = pre ++ @as([32]u8, undefined) ++ profile ++ runtime ++ engine ++
        le(249) ++ fixture ++ input ++ cap ++ suffix;
    resealEngine(&buffer);
    return buffer;
}

test "§10.2 a private cursor binds the engine, cut, command and endpoint" {
    const program = try issue();
    defer program.deinit();
    const saved = try startCursor(alloc, program, 2);
    defer saved.deinit();
    const sample = engineFixture();
    try std.testing.expectEqualSlices(u8, &sample, saved.bytes);
    const deny = std.testing.failing_allocator;
    const n = engine_bytes;
    const tail = n - 93;
    for ([_]usize{ 48, 50, 82, 88, 120, 126, 158, 182 }) |pos| {
        var altered = sample;
        altered[pos] ^= 1;
        resealEngine(&altered);
        const candidate = Cursor.restore(deny, program, &altered, saved.point, .{});
        try fails(error.IdentityMismatch, candidate);
        const reason = if (pos == 182) error.BadDigest else error.IdentityMismatch;
        try fails(reason, Cursor.decodeInert(deny, program, &altered, .{}));
    }
    var other_engine = saved.point;
    other_engine.endpoint.engine[0] ^= 1;
    try fails(error.IdentityMismatch, Cursor.restore(deny, program, &sample, other_engine, .{}));
    for ([_]usize{ tail, tail + 10, n - 26, n - 24, n - 16, n - 8 }) |pos| {
        var altered = sample;
        altered[pos] ^= 2;
        resealEngine(&altered);
        try fails(error.Malformed, Cursor.decodeInert(deny, program, &altered, .{}));
    }
    for ([_]usize{ tail + 2, tail + 10, tail + 19 }) |pos| {
        var altered = sample;
        altered[pos] ^= 1;
        resealEngine(&altered);
        try Cursor.decodeInert(alloc, program, &altered, .{});
        var different = saved.point;
        different.digest = altered[16..48].*;
        try fails(error.IdentityMismatch, Cursor.restore(deny, program, &altered, different, .{}));
    }
    var too_far = sample;
    too_far[n - 24] = 5;
    too_far[n - 16] = 12;
    resealEngine(&too_far);
    try fails(error.NotPrivate, Cursor.decodeInert(alloc, program, &too_far, .{}));
    too_far[n - 24] = 6;
    too_far[n - 16] = 13;
    resealEngine(&too_far);
    var allowance: usize = 6;
    try fails(error.NotPrivate, Cursor.decodeInert(
        alloc,
        program,
        &too_far,
        .{ .replay_fuel = &allowance },
    ));
    try equal(1, allowance);
    try fails(error.Exhausted, Cursor.decodeInert(deny, program, &sample, .{ .max_steps = 1 }));
    try fails(error.TooLarge, Cursor.decodeInert(deny, program, &sample, .{ .max_bytes = n - 1 }));
    try Cursor.decodeInert(alloc, program, &sample, .{ .max_bytes = n, .max_steps = 2 });
}

test "§10.2 reaching the last private epoch cannot spend the next unit of work" {
    const program = try issue();
    defer program.deinit();
    var last = command;
    last.initial_epoch = std.math.maxInt(u64) - 1;
    const run = try Cursor.begin(alloc, program, &fixture, expected, last, .{});
    defer run.deinit();
    var fuel: usize = 4;
    try equal(Dialog.Event.paused, try run.pump(&fuel));
    try equal(3, fuel);
    try fails(error.CounterExhausted, run.pump(&fuel));
    try equal(3, fuel);
    try fails(error.TooLarge, run.checkpoint(alloc, engine_bytes - 1));
    const saved = try run.checkpoint(alloc, engine_bytes);
    defer saved.deinit();
    try equal(std.math.maxInt(u64), saved.point.endpoint.epoch);
    const cold = try Cursor.restore(alloc, program, saved.bytes, saved.point, .{});
    defer cold.deinit();
    try fails(error.CounterExhausted, cold.pump(&fuel));
    try equal(3, fuel);
}

test "§10.3 the prior cut survives failed reservation and an interrupted failed reply" {
    const program = try Checked.issueRuntime(alloc, .{
        .replies = &.{.bit},
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{ .signature = 0, .body = &.{
            .{ .request = .{ .site = 0, .payload = 0, .repeatable = true } },
            .{ .require_true = 1 },
        }, .result = 1 }},
    }, .{}, .{
        .promise = "require reply",
        .rules = "literal",
        .observations = "return",
        .dependencies = "",
    }, 512);
    defer program.deinit();
    const guest = try Dialog.start(alloc, program, true, &names, capacity);
    defer guest.deinit();
    const cut = try (try capture(guest)).checkpoint(alloc, 512);
    defer cut.deinit();
    var input = command;
    input.identity = 0;
    const deny = std.testing.failing_allocator;
    try fails(error.InvalidCommand, Cursor.begin(deny, program, cut.bytes, cut.point, input, .{}));
    input.identity = command.identity;
    input.capacity.values = 2;
    try fails(error.NoSpace, Cursor.begin(alloc, program, cut.bytes, cut.point, input, .{}));
    input.capacity.values += 1;
    const run = try Cursor.begin(alloc, program, cut.bytes, cut.point, input, .{});
    defer run.deinit();
    var fuel: usize = 4;
    try equal(Dialog.Event.paused, try run.pump(&fuel));
    const saved = try run.checkpoint(alloc, 1024);
    defer saved.deinit();
    const cold = try Cursor.restore(alloc, program, saved.bytes, saved.point, .{});
    defer cold.deinit();
    for ([_]*Cursor{ run, cold }) |cursor| {
        fuel = 2;
        try fails(error.RequirementFailed, cursor.pump(&fuel));
        try fails(error.Finished, cursor.pump(&fuel));
        try fails(error.Finished, cursor.checkpoint(deny, 1024));
        try fails(error.NoBoundary, cursor.continuation());
        try equal(1, fuel);
    }
    input.identity += 1;
    input.answer = true;
    const retry = try Cursor.begin(alloc, program, cut.bytes, cut.point, input, .{});
    defer retry.deinit();
    fuel = 6;
    try equal(true, (try retry.pump(&fuel)).returned);
    try equal(0, fuel);
}

test "§10.2 restoration and subsequent progress share a physical allowance" {
    const program = try issue();
    defer program.deinit();
    const warm = try Cursor.begin(alloc, program, &fixture, expected, command, .{});
    defer warm.deinit();
    var ticks: usize = 4;
    try equal(Dialog.Event.paused, try warm.pump(&ticks));
    try equal(0, ticks);
    const saved = try warm.checkpoint(alloc, engine_bytes);
    defer saved.deinit();
    try equal(4, saved.point.endpoint.steps);
    ticks = 1;
    const next = (try warm.pump(&ticks)).request;
    try equal(0, ticks);
    try equal(names[0], next.name);
    try equal(true, next.payload);

    const limits = Cursor.Limits{ .replay_fuel = &ticks };
    for (0..6) |available| {
        ticks = available;
        if (available < 4) {
            const denied = std.testing.failing_allocator;
            try fails(error.Exhausted, Cursor.restore(
                denied,
                program,
                saved.bytes,
                saved.point,
                limits,
            ));
            try equal(available, ticks);
            continue;
        }
        const cold = try Cursor.restore(alloc, program, saved.bytes, saved.point, limits);
        defer cold.deinit();
        try equal(available - 4, ticks);
        const again = try cold.checkpoint(alloc, engine_bytes);
        defer again.deinit();
        try equal(saved.point, again.point);
        try fails(error.Exhausted, Cursor.decodeInert(alloc, program, again.bytes, limits));
        const result = try cold.pump(&ticks);
        try equal(0, ticks);
        if (available == 4) {
            try equal(Dialog.Event.paused, result);
        } else {
            try equal(next.name, result.request.name);
            try equal(next.payload, result.request.payload);
            try std.testing.expect(next.occurrence != result.request.occurrence);
        }
    }
}
