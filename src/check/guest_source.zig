const std = @import("std");
const data = @import("praxis_data");
const catalog = data.catalog;
const envelope = data.envelope;
const d = data.context.calls;
const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Contract = struct {
    promise: []const u8,
    rules: []const u8,
    observations: []const u8,
    dependencies: []const u8,
};

fn index(out: *Writer, value: usize) !void {
    const encoded = std.math.cast(u32, value) orelse return error.IndexTooLarge;
    try out.writeInt(u32, encoded, .little);
}

fn optional(out: *Writer, value: ?usize) !void {
    try out.writeByte(@intFromBool(value != null));
    if (value) |i| try index(out, i);
}

fn tag(out: *Writer, comptime Wire: type, value: anytype) !void {
    switch (value) {
        inline else => |k| try out.writeInt(u16, @backingInt(@field(Wire, @tagName(k))), .little),
    }
}

fn sort(out: *Writer, value: d.Sort) !void {
    try tag(out, catalog.CallSort, std.meta.activeTag(value));
    switch (value) {
        .unit, .bit, .byte, .cell, .byte_cell => {},
        .function, .binding => |i| try index(out, i),
    }
}

fn interfaces(out: *Writer, program: d.Program) !void {
    try out.writeInt(u64, program.signatures.len, .little);
    for (program.signatures) |sig| {
        try sort(out, sig.input);
        try sort(out, sig.output);
        try out.writeByte(@intFromBool(sig.requests));
        try out.writeByte(@intFromBool(sig.performs));
        try tag(out, catalog.CallReply, sig.perform_result);
    }
    try out.writeInt(u64, @max(program.operations, program.replies.len), .little);
    // The counting writer handles a repeated tag in one step. Expand it only
    // after the caller can store the admitted imports.
    const bit = std.mem.nativeToLittle(u16, @backingInt(catalog.CallReply.bit));
    try out.splatBytesAll(&std.mem.toBytes(bit), program.operations);
    for (program.replies) |r| try tag(out, catalog.CallReply, r);
}

fn operation(out: *Writer, op: d.Op) !void {
    if (op == .request and op.request.successor_target == .performer) {
        try tag(out, catalog.CallOp, catalog.CallOp.request_performer);
    } else {
        try tag(out, catalog.CallOp, std.meta.activeTag(op));
    }
    switch (op) {
        .literal => |bit| try out.writeByte(@intFromBool(bit)),
        .byte => |byte| try out.writeByte(byte),
        .add_bytes, .both, .xor_bits, .write, .call => |pair| {
            try index(out, pair[0]);
            try index(out, pair[1]);
        },
        .bit_at => |b| {
            try index(out, b.value);
            try out.writeByte(b.index);
        },
        .copy, .negate, .fresh, .read, .perform => |i| try index(out, i),
        .close => |c| {
            try index(out, c.block);
            try optional(out, c.capture);
        },
        .handle => |h| {
            try index(out, h.body);
            try index(out, h.argument);
            try index(out, h.clause);
            try optional(out, h.on_return);
            try out.writeByte(@intFromBool(h.allow_shallow));
            try out.writeByte(@intFromBool(h.successors != null));
            if (h.successors) |range| {
                try catalog.checkLocalSlots(range.first, range.count);
                try index(out, range.first);
                try index(out, range.count);
            }
        },
        .request => |r| {
            try index(out, r.site);
            try index(out, r.payload);
            try out.writeByte(@intFromBool(r.repeatable));
            try optional(out, r.computation);
            try optional(out, r.nested);
        },
    }
}

fn blocks(out: *Writer, program: d.Program) !void {
    try out.writeInt(u64, program.blocks.len, .little);
    for (program.blocks) |b| {
        try index(out, b.signature);
        try out.writeByte(@intFromBool(b.capture != null));
        if (b.capture) |capture| try sort(out, capture);
        try out.writeInt(u64, b.body.len, .little);
        for (b.body) |op| try operation(out, op);
        try index(out, b.result);
        try out.writeByte(@intFromBool(b.branch != null));
        if (b.branch) |edge| {
            try index(out, edge.when);
            try index(out, edge.target);
        }
    }
}

fn source(out: *Writer, program: d.Program) !void {
    try out.writeInt(u16, catalog.open_profile, .little);
    try interfaces(out, program);
    try blocks(out, program);
    try index(out, program.entry);
}

// A block body can be shared by many blocks. Count each occurrence. Admission
// bounds the total instruction count by usize. Encoded bytes can exceed u64.
const Counter = struct {
    bytes: u128 = 0,
    writer: Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn drain(w: *Writer, slices: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *Counter = @alignCast(@fieldParentPtr("writer", w));
        const n = Writer.countSplat(slices, splat);
        self.bytes += n;
        return n;
    }
};

const domain = "Praxis/Open/1\x00";
const max_digest_bytes = std.math.maxInt(u64) / 8;

fn fields(contract: Contract) [4][]const u8 {
    return .{ contract.promise, contract.rules, contract.observations, contract.dependencies };
}

pub fn sourceSize(program: d.Program, contract: Contract) !u64 {
    var count = Counter{};
    try source(&count.writer, program);
    // The binding includes the domain and five length-prefixed strings.
    var total = domain.len + @sizeOf(u64) + count.bytes;
    for (fields(contract)) |field| total += @sizeOf(u64) + @as(u128, field.len);
    if (total > max_digest_bytes) return error.TooLarge;
    return @intCast(count.bytes);
}

// Leave space for the buffered prefix in Writer and Sha256, even with
// nearly address-space-sized contract fields on 32-bit targets.
fn parts(bytes: []const u8) [2][]const u8 {
    const split = @min(bytes.len, std.math.maxInt(usize) / 2);
    return .{ bytes[0..split], bytes[split..] };
}

pub fn bind(program: d.Program, contract: Contract, source_len: u64) ![32]u8 {
    var scratch: [1024]u8 = undefined;
    var sink = Writer.Discarding.init(&.{});
    var hashed = sink.writer.hashed(Sha256.init(.{}), &scratch);
    const out = &hashed.writer;
    try out.writeAll(domain);
    try out.writeInt(u64, source_len, .little);
    try source(out, program);
    for (fields(contract)) |field| {
        try out.writeInt(u64, field.len, .little);
        for (parts(field)) |part| try out.writeAll(part);
    }
    try out.flush();
    return hashed.hasher.finalResult();
}

fn ruleDigest(rules: []const u8) ![32]u8 {
    const size = std.math.add(usize, 2, rules.len) catch return error.TooLarge;
    var hash = Sha256.init(.{});
    hash.update(&envelope.prefix(.catalog, size));
    hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u16, catalog.open_profile)));
    for (parts(rules)) |part| hash.update(part);
    return hash.finalResult();
}

pub fn identity(issued: []const u8) @import("root.zig").Identity {
    const offset = envelope.header_size + 2;
    return .{ .binding = issued[offset..][0..32].*, .digest = issued[16..envelope.header_size].* };
}

fn body(
    out: *Writer,
    program: d.Program,
    binding: [32]u8,
    rules: [32]u8,
    support: []const u8,
) !void {
    try out.writeInt(u16, catalog.open_profile, .little);
    try out.writeAll(&binding);
    try out.writeInt(u16, @backingInt(catalog.Kind.catalog), .little);
    try out.writeInt(u16, catalog.version, .little);
    try out.writeInt(u16, catalog.open_profile, .little);
    try out.writeAll(&rules);
    try out.writeInt(u64, 0, .little);
    try interfaces(out, program);
    try out.writeInt(u64, 0, .little);
    try blocks(out, program);
    try out.writeInt(u64, 0, .little);
    try out.writeInt(u64, 1, .little);
    try out.writeInt(u16, @backingInt(catalog.CallBody.literal), .little);
    try out.writeInt(u64, 1, .little);
    try index(out, program.entry);
    try out.writeInt(u64, 0, .little);
    try out.writeInt(u64, support.len, .little);
    try out.writeAll(support);
    try out.writeInt(u64, 1, .little);
    try index(out, program.entry);
}

pub fn runtimeSize(program: d.Program, contract: Contract, limit: usize) !usize {
    if (program.operations > limit / @sizeOf(u16)) return error.TooLarge;
    _ = std.math.add(usize, 2, contract.rules.len) catch return error.TooLarge;
    var count = Counter{};
    try body(&count.writer, program, @splat(0), @splat(0), contract.dependencies);
    const total = @as(u128, envelope.header_size) + count.bytes;
    if (total > limit) return error.TooLarge;
    if (total > std.math.maxInt(usize) / 4) return error.OutOfMemory;
    if (16 + count.bytes > max_digest_bytes) return error.TooLarge;
    return @intCast(total);
}

pub fn emit(
    bytes: []u8,
    program: d.Program,
    binding: [32]u8,
    contract: Contract,
) ![]const u8 {
    const rules = try ruleDigest(contract.rules);
    const header = envelope.header_size;
    const size = bytes.len - header;
    bytes[0..16].* = envelope.prefix(.runtime, size);
    var out = Writer.fixed(bytes[header..]);
    try body(&out, program, binding, rules, contract.dependencies);
    std.debug.assert(out.end == size);
    bytes[16..header].* = envelope.digest(bytes[0..16], bytes[header..]);
    return bytes;
}
