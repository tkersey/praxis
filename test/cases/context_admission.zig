const std = @import("std");
const p = @import("praxis");
const d = p.data.context.calls;
const Checked = p.check.context.CheckedProgram;
const Guest = p.run.context.Guest;
const testing = std.testing;
const alloc = testing.allocator;
const fails = testing.expectError;
const equal = testing.expectEqual;
const unary: d.Signature = .{ .input = .bit, .output = .bit };
const signatures = [_]d.Signature{ unary, .{ .input = .{ .function = 0 }, .output = .bit } };
const client = [_]d.Op{
    .{ .fresh = 0 },
    .{ .close = .{ .block = 1, .capture = 1 } },
    .{ .close = .{ .block = 3 } },
    .{ .call = .{ 3, 2 } },
    .{ .read = 1 },
    .{ .xor_bits = .{ 4, 5 } },
};
const blocks = [_]d.Block{
    .{ .signature = 0, .body = &client, .result = 6 },
    .{
        .signature = 0,
        .capture = .cell,
        .body = &.{ .{ .read = 1 }, .{ .negate = 2 }, .{ .write = .{ 1, 3 } } },
        .result = 3,
        .branch = .{ .when = 2, .target = 2 },
    },
    .{
        .signature = 0,
        .capture = .cell,
        .body = &.{
            .{ .read = 1 },
            .{ .negate = 2 },
            .{ .both = .{ 0, 2 } },
            .{ .xor_bits = .{ 3, 4 } },
        },
        .result = 5,
    },
    .{ .signature = 1, .body = &.{ .{ .literal = false }, .{ .call = .{ 0, 1 } } }, .result = 2 },
};
const source: d.Program = .{ .signatures = &signatures, .blocks = &blocks };
const contract: Checked.Contract = .{
    .promise = "ab",
    .rules = "c",
    .observations = "d\x00",
    .dependencies = "e",
};

fn sourceBinding(input: d.Program) ![32]u8 {
    const checked = try Checked.admitBound(alloc, input, .{}, contract);
    defer checked.deinit();
    return checked.binding() orelse error.MissingBinding;
}

test "Praxis/Open/1 binds a literal program in canonical field order" {
    try canonicalRequest(false);
    try canonicalRequest(true);
}

fn canonicalRequest(comptime performer: bool) !void {
    var imports: [1026]d.ReplyKind = undefined;
    for (&imports, 0..) |*kind, i| kind.* = if (i % 2 == 0) .bit else .byte;
    const input: d.Program = .{
        .signatures = &.{
            .{ .input = .bit, .output = .bit, .requests = true, .perform_result = .byte },
        },
        .replies = &imports,
        .blocks = &.{.{
            .signature = 0,
            .body = &.{
                .{ .request = .{
                    .site = 1,
                    .payload = 0,
                    .repeatable = true,
                    .successor_target = if (performer) .performer else .ambient,
                } },
                .{ .bit_at = .{ .value = 1, .index = 7 } },
                .{ .xor_bits = .{ 0, 2 } },
            },
            .result = 3,
            .branch = .{ .when = 3, .target = 0 },
        }},
    };
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("Praxis/Open/1\x00");
    hash.update(&.{
        98, 8, 0, 0, 0, 0, 0, 0, // 2146 source bytes
        2, 0, // literal profile
        1, 0, 0, 0, 0, 0, 0, 0, // signatures
        2, 0, 2, 0, 1, 0, 2, 0, // bit -> bit, requests, no performs, byte
        2, 4, 0, 0, 0, 0, 0, 0, // 1026 imports
    });
    for (0..513) |_| hash.update(&.{ 1, 0, 2, 0 });
    hash.update(&.{
        1, 0, 0, 0, 0, 0, 0, 0, // blocks
        0, 0, 0, 0, 0, // signature 0, no capture
        3, 0, 0, 0, 0, 0, 0, 0, // body
    });
    hash.update(if (performer) &.{ 17, 0 } else &.{ 16, 0 });
    hash.update(&.{
        1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, // request payload
        4, 0, 1, 0, 0, 0, 7, // bit_at
        8, 0, 0, 0, 0, 0, 2, 0, 0, 0, // xor_bits
        3, 0, 0, 0, // result
        1, 3, 0, 0, 0, 0, 0, 0, 0, // branch
        0, 0, 0, 0, // entry
        2, 0, 0, 0, 0, 0, 0, 0, 'a', 'b', // promise
        1, 0, 0, 0, 0, 0, 0, 0, 'c', // rules
        2, 0, 0, 0, 0, 0, 0, 0, 'd', 0, // observations
        1, 0, 0, 0, 0, 0, 0, 0, 'e', // dependencies
    });
    const expected = hash.finalResult();
    try equal(expected, try sourceBinding(input));
    const issued = try Checked.issueRuntime(alloc, input, .{}, contract, 4096);
    defer issued.deinit();
    const image = issued.runtime().?;
    try equal(expected, image.identity.binding);
    // §11.1. The first instruction follows the header, catalogs and block prefix.
    const offset = 48 + 34 + 38 + 8 + 16 + 8 + imports.len * 2 + 8 + 8 + 13;
    const tag = std.mem.readInt(u16, image.bytes[offset..][0..2], .little);
    try equal(@as(u16, if (performer) 17 else 16), tag);
}

test "bound admission normalizes bit imports and retains unused source distinctions" {
    var sigs = [_]d.Signature{unary};
    var defs = [_]d.Block{
        .{ .signature = 0, .body = &.{}, .result = 0 },
        .{ .signature = 0, .body = &.{.{ .literal = true }}, .result = 1 },
    };
    var input: d.Program = .{ .signatures = &sigs, .blocks = &defs, .operations = 2 };
    const ordinary = try Checked.admit(alloc, input, .{});
    defer ordinary.deinit();
    try equal(null, ordinary.binding());
    const expected = try sourceBinding(input);
    input.operations = 0;
    input.replies = &.{ .bit, .bit };
    try equal(expected, try sourceBinding(input));
    var rules = "bc".*;
    const reframed = try Checked.admitBound(alloc, input, .{}, .{
        .promise = "a",
        .rules = &rules,
        .observations = "d\x00",
        .dependencies = "e",
    });
    defer reframed.deinit();
    const retained = reframed.binding().?;
    try testing.expect(!std.meta.eql(expected, retained));
    rules[1] = 'z';
    sigs[0].requests = true;
    try testing.expect(!std.meta.eql(expected, try sourceBinding(input)));
    sigs[0] = .{ .input = .bit, .output = .bit, .perform_result = .byte };
    try testing.expect(!std.meta.eql(expected, try sourceBinding(input)));
    sigs[0] = unary;
    defs[1].body = &.{.{ .literal = false }};
    try testing.expect(!std.meta.eql(expected, try sourceBinding(input)));
    defs[1].result = 2;
    try fails(error.InvalidSlot, sourceBinding(input));
    try equal(retained, reframed.binding().?);
}

fn fixtureDigest(prefix: []const u8, body: []const u8) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(prefix);
    hash.update(body);
    return hash.finalResult();
}

fn runtimeFixture(binding: [32]u8, comptime substitute: bool) [if (substitute) 248 else 245]u8 {
    const zero: [8]u8 = @splat(0);
    const one = [_]u8{ 1, 0, 0, 0, 0, 0, 0, 0 };
    const catalog = fixtureDigest("PRAX\x01\x00\x18\x00\x03\x00\x00\x00\x00\x00\x00\x00", &.{
        2,
        0,
        'c',
    });
    const code = if (substitute)
        one ++ [_]u8{ 1, 0, 1, 1, 0, 0, 0, 0 } // literal true, result 1, no branch
    else
        zero ++ [_]u8{ 0, 0, 0, 0, 0 }; // no instructions, result 0, no branch
    const body = [_]u8{ 2, 0 } ++ binding ++ [_]u8{ 24, 0, 1, 0, 2, 0 } ++ catalog ++
        zero ++ one ++ [_]u8{ 2, 0, 2, 0, 0, 0, 1, 0 } ++ // inline types, bit -> bit
        zero ++ zero ++ // no imports or constants
        one ++ [_]u8{ 0, 0, 0, 0, 0 } ++ code ++ // signature 0, no capture
        zero ++ one ++ [_]u8{ 1, 0 } ++ // inline handlers, literal body
        one ++ [_]u8{ 0, 0, 0, 0 } ++ zero ++ // entry and inline exits
        one ++ [_]u8{'e'} ++ one ++ [_]u8{ 0, 0, 0, 0 }; // support and root
    const header = "PRAX".* ++ [_]u8{ 1, 0, 11, 0, body.len, 0, 0, 0, 0, 0, 0, 0 };
    return header ++ fixtureDigest(&header, &body) ++ body;
}

test "literal operands retain their table types and the data writer reproduces the body" {
    const c = p.data.catalog;
    const ids = .{ c.SignatureId, c.BlockId, c.ImportId, c.SlotId };
    inline for (ids, 0..) |Id, i| {
        try equal(32, @bitSizeOf(Id));
        inline for (ids, 0..) |Other, j| try testing.expect((Id == Other) == (i == j));
    }
    try equal(c.ImportId, @FieldType(c.CallRequest, "site"));
    try equal(c.SlotId, @FieldType(c.CallRequest, "payload"));
    try equal(?c.SlotId, @FieldType(c.CallRequest, "computation"));
    try equal(?c.BlockId, @FieldType(c.CallRequest, "nested"));
    const input: d.Program = .{
        .signatures = &.{unary},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    };
    const binding: [32]u8 = @splat(7);
    const fixture = runtimeFixture(binding, false);
    const expected = fixture[48..];
    var bytes: [expected.len]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    try p.data.literal.body(&out, input, binding, expected[40..72].*, "e");
    try testing.expectEqualSlices(u8, expected, out.buffered());
}

test "§10.2 literal writers stream shorthand independently of storage limits" {
    const wire = p.data.literal;
    var input = d.Program{
        .signatures = &.{unary},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    };
    for ([_]usize{ 1 << 30, std.math.maxInt(u32) }) |n| {
        input.operations = n;
        var dest = std.Io.Writer.Discarding.init(&.{});
        const tags = 2 * @as(u64, n);
        try wire.source(&dest.writer, input);
        try equal(56 + tags, dest.fullCount());
        dest.count = 0;
        try wire.preimage(&dest.writer, input, contract);
        try equal(116 + tags, dest.fullCount());
        dest.count = 0;
        try wire.body(&dest.writer, input, @splat(0), @splat(0), "e");
        try equal(197 + tags, dest.fullCount());
    }
}

test "§10.2 literal writers refuse an unrepresentable length before output" {
    if (@bitSizeOf(usize) < 64) return;
    const wire = p.data.literal;
    const max = std.math.maxInt(u64) / 8;
    var input = d.Program{
        .signatures = &.{unary},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    };
    var dest = std.Io.Writer.Discarding.init(&.{});
    var opts = contract;
    opts.dependencies = "ef";
    input.operations = (max - 117) / 2;
    try wire.preimage(&dest.writer, input, opts);
    try equal(max, dest.fullCount());
    dest.count = 0;
    opts.dependencies = "efg";
    try fails(error.TooLarge, wire.preimage(&dest.writer, input, opts));
    try equal(0, dest.fullCount());

    // The digest covers a 16-byte prefix, 197 fixed bytes and two bytes per import.
    input.operations = (max - 213) / 2;
    try wire.body(&dest.writer, input, @splat(0), @splat(0), "e");
    try equal(max - 16, dest.fullCount());
    dest.count = 0;
    try fails(error.TooLarge, wire.body(&dest.writer, input, @splat(0), @splat(0), "ef"));
    input.operations = std.math.maxInt(usize);
    try fails(error.TooLarge, wire.source(&dest.writer, input));
    try equal(0, dest.fullCount());
}

test "§10.2 performer tags require repeatability even for a standalone writer" {
    const wire = p.data.literal;
    const op = d.Op{ .request = .{ .site = 0, .payload = 0, .successor_target = .performer } };
    const input = d.Program{
        .signatures = &.{.{ .input = .bit, .output = .bit, .requests = true }},
        .blocks = &.{.{ .signature = 0, .body = &.{op}, .result = 1 }},
        .operations = 1,
    };
    var dest = std.Io.Writer.Discarding.init(&.{});
    try fails(error.OneShot, wire.source(&dest.writer, input));
    try fails(error.OneShot, wire.preimage(&dest.writer, input, contract));
    try fails(error.OneShot, wire.body(&dest.writer, input, @splat(0), @splat(0), "e"));
    try equal(0, dest.fullCount());
}

test "§10.2 literal runtime matches bytes and rejects rehashed code with the old binding" {
    const input: d.Program = .{
        .signatures = &.{unary},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    };
    const bound = try Checked.admitBound(alloc, input, .{}, contract);
    defer bound.deinit();
    const binding = bound.binding().?;
    const bytes = runtimeFixture(binding, false);
    const expected: p.check.Identity = .{ .binding = binding, .digest = bytes[16..48].* };
    try testing.expect(bound.runtime() == null);
    try fails(error.NoRuntime, bound.verifyRuntime(&bytes, expected));
    try fails(error.TooLarge, Checked.issueRuntime(alloc, input, .{}, contract, bytes.len - 1));
    const checked = try Checked.issueRuntime(alloc, input, .{}, contract, bytes.len);
    defer checked.deinit();
    const image = checked.runtime().?;
    try equal(expected, image.identity);
    try testing.expectEqualSlices(u8, &bytes, image.bytes);
    for (0..bytes.len) |i| {
        try fails(error.IdentityMismatch, checked.verifyRuntime(bytes[0..i], expected));
    }
    try fails(error.IdentityMismatch, checked.verifyRuntime(&(bytes ++ [_]u8{0}), expected));
    var malformed = bytes;
    malformed[48] = 1; // finite profile
    try fails(error.IdentityMismatch, checked.verifyRuntime(&malformed, expected));
    var wrong = expected;
    wrong.binding[0] ^= 1;
    try fails(error.IdentityMismatch, checked.verifyRuntime(&bytes, wrong));
    const changed = runtimeFixture(binding, true);
    const replaced: p.check.Identity = .{ .binding = binding, .digest = changed[16..48].* };
    try fails(error.IdentityMismatch, checked.verifyRuntime(&bytes, replaced));
    try fails(error.IdentityMismatch, checked.verifyRuntime(&changed, expected));
    try fails(error.IdentityMismatch, checked.verifyRuntime(&changed, replaced));
    try checked.verifyRuntime(&bytes, expected);
}

fn resolveRuntime(a: std.mem.Allocator) !void {
    const resolver = blk: {
        const ops = try a.dupe(d.Op, &client);
        defer a.free(ops);
        var defs = blocks;
        defs[0].body = ops;
        break :blk try Checked.issueRuntime(a, .{
            .signatures = &signatures,
            .blocks = &defs,
        }, .{}, contract, 4096);
    };
    defer resolver.deinit();
    const issuer = try Checked.issueRuntime(a, source, .{}, contract, 4096);
    defer issuer.deinit();
    const image = issuer.runtime().?;
    try resolver.verifyRuntime(image.bytes, image.identity);
    const guest = try Guest.start(a, resolver, true, exact);
    defer guest.deinit();
    var fuel: usize = 19;
    try equal(@as(?bool, true), try guest.pump(&fuel));
}

test "literal runtime outlives source storage at every allocation boundary" {
    try testing.checkAllAllocationFailures(alloc, resolveRuntime, .{});
}

test "§6.1 check every reference and exit before execution, including unused blocks" {
    var program = source;
    var copy = blocks;
    program.blocks = &copy;
    program.entry = 1;
    try fails(error.InvalidEntry, Checked.admit(alloc, program, .{}));
    program.entry = 0;
    copy[1].branch.?.target = blocks.len;
    try fails(error.InvalidTarget, Checked.admit(alloc, program, .{}));
    copy[1].branch.?.target = 3;
    try fails(error.InvalidCapture, Checked.admit(alloc, program, .{}));
    copy[1].branch = null;
    copy[2].result = 1;
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    copy[2].signature = signatures.len;
    try fails(error.InvalidSignature, Checked.admit(alloc, program, .{}));
    copy = blocks;
    copy[1].branch.?.when = 4; // write returns unit
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    copy = blocks;
    var body = client;
    copy[0].body = &body;
    body[1] = .{ .close = .{ .block = 1 } };
    try fails(error.InvalidCapture, Checked.admit(alloc, program, .{}));
    body[1] = .{ .close = .{ .block = 1, .capture = 0 } };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    body[1] = .{ .close = .{ .block = 1, .capture = 2 } };
    try fails(error.InvalidSlot, Checked.admit(alloc, program, .{}));
    body = client;
    body[3] = .{ .call = .{ 3, 3 } };
    try fails(error.WrongSort, Checked.admit(alloc, program, .{}));
    var sigs = signatures;
    sigs[1].input = .{ .function = signatures.len };
    program.signatures = &sigs;
    try fails(error.InvalidSignature, Checked.admit(alloc, program, .{}));
}

const exact: p.run.context.Capacity = .{ .frames = 3, .values = 16, .closures = 2, .cells = 1 };

fn checkOwnership(a: std.mem.Allocator) !void {
    var body = client;
    var local = blocks;
    local[0].body = &body;
    const program = try Checked.admit(a, .{
        .signatures = &signatures,
        .blocks = &local,
    }, .{ .signatures = 2, .blocks = 4, .operations = 15 });
    defer program.deinit();
    body[0] = .{ .literal = false };
    local[0].result = 1;
    for ([_]bool{ false, true }) |bit| {
        const guest = try Guest.start(a, program, bit, exact);
        defer guest.deinit();
        var fuel: usize = 40;
        try equal(@as(?bool, bit), try guest.pump(&fuel));
        try equal(@as(usize, if (bit) 21 else 26), fuel);
    }
}

test "§6.2 admitted closures outlive source and allocation failures retain no state" {
    try testing.checkAllAllocationFailures(alloc, checkOwnership, .{});
}

test "§6.2 exhaust each bound independently and rerun the same program at capacity" {
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .signatures = 1 }));
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .blocks = 3 }));
    try fails(error.TooLarge, Checked.admit(alloc, source, .{ .operations = 14 }));
    const program = try Checked.admit(alloc, source, .{});
    defer program.deinit();
    try fails(error.NoSpace, Guest.start(alloc, program, true, .{ .frames = 0 }));
    try fails(error.NoSpace, Guest.start(alloc, program, true, .{ .values = 6 }));
    inline for (.{ "frames", "values", "cells", "closures" }) |field| {
        var space = exact;
        @field(space, field) -= 1;
        const guest = try Guest.start(alloc, program, true, space);
        defer guest.deinit();
        var fuel: usize = 32;
        try fails(error.NoSpace, guest.pump(&fuel));
        const left = fuel;
        try fails(error.NoSpace, guest.pump(&fuel));
        try equal(left - 1, fuel);
        const neighbor = try Guest.start(alloc, program, true, exact);
        defer neighbor.deinit();
        fuel = 19;
        try equal(@as(?bool, true), try neighbor.pump(&fuel));
        try equal(0, fuel);
    }
}

test "a recursive argument type admits self-application without evaluating its body" {
    const f: d.Sort = .{ .function = 1 };
    const sigs = [_]d.Signature{ unary, .{
        .input = f,
        .output = .bit,
    }, .{ .input = f, .output = .bit } };
    const entry = [_]d.Op{ .{ .close = .{ .block = 1, .capture = 0 } }, .{ .call = .{ 1, 1 } } };
    var defs = [_]d.Block{
        .{ .signature = 0, .body = &entry, .result = 2 },
        .{ .signature = 2, .capture = .bit, .body = &.{.{ .negate = 1 }}, .result = 2 },
    };
    const input: d.Program = .{ .signatures = &sigs, .blocks = &defs };
    try fails(error.WrongSort, Checked.admit(alloc, input, .{}));
    defs[1].signature = 1;
    const checked = try Checked.admit(alloc, input, .{});
    defer checked.deinit();
    const guest = try Guest.start(alloc, checked, true, .{});
    defer guest.deinit();
    var fuel: usize = 3;
    try equal(@as(?bool, null), try guest.pump(&fuel));
    fuel = 2;
    try equal(@as(?bool, false), try guest.pump(&fuel));
    try equal(0, fuel);
}

test "§5 deinitialization releases each aligned private workspace in reverse order" {
    var data: [8192]u8 align(16) = undefined;
    var work: [8192]u8 align(16) = undefined;
    var storage = std.heap.FixedBufferAllocator.init(&data);
    var session = std.heap.FixedBufferAllocator.init(&work);
    for (0..32) |_| {
        {
            const program = try Checked.admit(storage.allocator(), source, .{});
            defer program.deinit();
            const guest = try Guest.start(session.allocator(), program, true, exact);
            defer guest.deinit();
            var fuel: usize = 19;
            try equal(@as(?bool, true), try guest.pump(&fuel));
        }
        try equal(0, session.end_index);
        try equal(0, storage.end_index);
        var imported = source;
        imported.operations = 1;
        try fails(
            error.TooLarge,
            Checked.issueRuntime(storage.allocator(), imported, .{}, contract, 1),
        );
        try equal(0, storage.end_index);
        const issued = try Checked.issueRuntime(
            storage.allocator(),
            imported,
            .{},
            contract,
            data.len,
        );
        issued.deinit();
        try equal(0, storage.end_index);
    }
}

test "§10.3 failed runtime emission leaves arena capacity for a different contract" {
    var data: [8192]u8 align(16) = undefined;
    var space = std.heap.FixedBufferAllocator.init(&data);
    var arena = std.heap.ArenaAllocator.init(space.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    a.free(try a.alloc(u8, 4096));
    const sentinel = try a.alloc(u8, 1);
    sentinel[0] = 57;
    const tail = try space.allocator().alloc(u8, data.len - space.end_index);
    defer space.allocator().free(tail);
    const dependencies: [8192]u8 = @splat(3);
    var large = contract;
    large.dependencies = &dependencies;
    for (0..8) |_| {
        try fails(error.OutOfMemory, Checked.issueRuntime(a, source, .{}, large, 16384));
        const issued = try Checked.issueRuntime(a, source, .{}, contract, data.len);
        defer issued.deinit();
        const image = issued.runtime().?;
        try issued.verifyRuntime(image.bytes, image.identity);
        try equal(57, sentinel[0]);
    }
}

test "§6.1 distant slots retain each call result and each level of indirection" {
    const n = 1024;
    var ops: [n]d.Op = @splat(.{ .copy = 0 });
    ops[0] = .{ .close = .{ .block = 1 } };
    ops[1] = .{ .call = .{ 1, 0 } };
    ops[2] = .{ .read = 2 };
    ops[3] = .{ .fresh = 3 };
    ops[4] = .{ .read = 4 };
    ops[5] = .{ .call = .{ 5, 0 } };
    ops[6] = .{ .fresh = 6 };
    ops[7] = .{ .read = 7 };
    for (ops[8..512], 8..) |*op, i| op.* = .{ .copy = i };
    ops[n - 5] = .{ .write = .{ 2, 5 } };
    ops[n - 4] = .{ .write = .{ 7, 512 } };
    ops[n - 3] = .{ .call = .{ 3, 6 } };
    ops[n - 2] = .{ .read = 7 };
    ops[n - 1] = .{ .both = .{ n - 1, n - 2 } };
    const product: d.Signature = .{ .input = .bit, .output = .{ .binding = 0 } };
    const guest: d.Program = .{
        .signatures = &.{ unary, product },
        .blocks = &.{
            .{ .signature = 0, .body = &ops, .result = n },
            .{ .signature = 1, .body = &.{
                .{ .close = .{ .block = 2 } }, .{ .fresh = 1 },
            }, .result = 2 },
            .{ .signature = 0, .body = &.{}, .result = 0 },
        },
    };
    const checked = try Checked.admit(alloc, guest, .{});
    defer checked.deinit();
    for ([_]usize{ 1, 2, 3, 4, 5, 7, n, n + 1 }) |bad| {
        ops[n - 1] = .{ .both = .{ 512, bad } };
        const err = if (bad >= n) error.InvalidSlot else error.WrongSort;
        try fails(err, Checked.admit(alloc, guest, .{}));
    }
    const running = try Guest.start(alloc, checked, true, .{ .values = n + 4 });
    defer running.deinit();
    var budget: usize = n + 6;
    try equal(@as(?bool, true), try running.pump(&budget));
    try equal(0, budget);
}

test "§10.3 issuance shares the program reservation including shorthand imports" {
    var input = source;
    input.operations = 2;
    var once = testing.FailingAllocator.init(alloc, .{ .fail_index = 1 });
    const issued = try Checked.issueRuntime(once.allocator(), input, .{}, contract, 4096);
    defer issued.deinit();
    try testing.expect(!once.has_induced_failure);
    const image = issued.runtime().?;
    input.operations = 0;
    input.replies = &.{ .bit, .bit };
    const n = image.bytes.len;
    try fails(error.TooLarge, Checked.issueRuntime(alloc, input, .{}, contract, n - 1));
    const explicit = try Checked.issueRuntime(alloc, input, .{}, contract, n);
    defer explicit.deinit();
    try explicit.verifyRuntime(image.bytes, image.identity);
}

test "§10.3 a shorthand import count does not require expansion before reservation" {
    var buf: [4096]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const a = fixed.allocator();
    const prefix = try a.alloc(u8, 1);
    prefix[0] = 37;
    const max = std.math.maxInt(usize);
    const limits: p.check.context.Limits = .{ .imports = max };
    var input = source;
    for ([_]usize{ max / 4, max / 2, max }) |count| {
        input.operations = count;
        try fails(error.OutOfMemory, Checked.admitBound(a, input, limits, contract));
        try fails(error.OutOfMemory, Checked.issueRuntime(a, input, limits, contract, max));
        try equal(1, fixed.end_index);
    }
    input.operations = max / 4;
    const short = 2 * input.operations;
    try fails(error.TooLarge, Checked.issueRuntime(a, input, limits, contract, short));
    input.operations = 3;
    (try Checked.issueRuntime(a, input, limits, contract, buf.len)).deinit();
    try equal(1, fixed.end_index);
    try equal(37, prefix[0]);
}

test "§10.2 shorthand across the writer buffer binds and issues the explicit bits" {
    const replies: [2049]d.ReplyKind = @splat(.bit);
    var input = source;
    input.operations = replies.len;
    const issued = try Checked.issueRuntime(alloc, input, .{}, contract, 8192);
    defer issued.deinit();
    input.operations = 0;
    input.replies = &replies;
    const image = issued.runtime().?;
    try equal(try sourceBinding(input), image.identity.binding);
    const explicit = try Checked.issueRuntime(alloc, input, .{}, contract, image.bytes.len);
    defer explicit.deinit();
    try explicit.verifyRuntime(image.bytes, image.identity);
}

test "§10.3 an issued shorthand needs only the image and fixed program storage" {
    const count = 4096;
    const input: d.Program = .{
        .operations = count,
        .signatures = &.{unary},
        .blocks = &.{.{ .signature = 0, .body = &.{}, .result = 0 }},
    };
    var space: [2 * count + 1024]u8 align(16) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&space);
    const a = fixed.allocator();
    const prior = try a.alloc(u8, 1);
    prior[0] = 37;
    {
        const program = try Checked.issueRuntime(a, input, .{}, contract, space.len);
        defer program.deinit();
        try equal(count, program.imports());
        try equal(d.ReplyKind.bit, program.replyKind(count - 1).?);
        try equal(null, program.replyKind(count));
        const image = program.runtime().?;
        try equal(try sourceBinding(input), image.identity.binding);
        try program.verifyRuntime(image.bytes, image.identity);
    }
    try equal(1, fixed.end_index);
    try equal(37, prior[0]);
}

test "literal slots include the last u32 destination with or without a capture" {
    const slots = p.data.catalog.checkLocalSlots;
    const last = std.math.maxInt(u32);
    try slots(1, last);
    try slots(2, last - 1);
    try fails(error.IndexTooLarge, slots(2, last));
    try slots(last, 0);
    try slots(last, 1);
    try slots(last - 1, 2);
    try fails(error.IndexTooLarge, slots(last, 2));
    try fails(error.IndexTooLarge, slots(last - 1, 3));
    if (@bitSizeOf(usize) > 32) {
        try fails(error.IndexTooLarge, slots(1, last + 1));
        try fails(error.IndexTooLarge, slots(last + 1, 0));
    }
}

test "literal admission checks the entire encoded length before reserving storage" {
    if (@bitSizeOf(usize) < 64) return;
    var buffer: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const a = fixed.allocator();
    const prefix = try a.alloc(u8, 1);
    prefix[0] = 91;
    const max = std.math.maxInt(usize);
    const limits = p.check.context.Limits{ .imports = max };
    var input = source;
    // Two bytes per import. The imports alone fit the digest length field,
    // but adding even the surrounding record's length prefixes crosses it.
    input.operations = std.math.maxInt(u64) / 16;
    try fails(error.TooLarge, Checked.admitBound(a, input, limits, contract));
    try fails(error.TooLarge, Checked.issueRuntime(a, input, limits, contract, max));
    try equal(1, fixed.end_index);
    input.operations = 1;
    (try Checked.issueRuntime(a, input, limits, contract, buffer.len)).deinit();
    try equal(1, fixed.end_index);
    try equal(91, prefix[0]);
}
