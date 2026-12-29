//! Canonical literal field writers. These check representation, not guest semantics.
//! Keep inputs stable and disjoint from output. Use a writer with room for the
//! total count and a buffer of at most half the address space. Discard partial
//! output on error.
const envelope = @import("envelope.zig");
const std = @import("std");
const catalog = @import("catalog.zig");
const d = @import("calls.zig");
const Writer = std.Io.Writer;

pub const Contract = struct {
    promise: []const u8,
    rules: []const u8,
    observations: []const u8,
    dependencies: []const u8,
};

fn local(comptime Id: type, raw: usize) error{IndexTooLarge}!Id {
    return @fromBackingInt(std.math.cast(u32, raw) orelse return error.IndexTooLarge);
}

fn writeField(out: *Writer, comptime T: type, raw: anytype) !void {
    if (T == bool) return out.writeByte(@intFromBool(raw));
    if (T == catalog.CallSpan) {
        try catalog.checkLocalSlots(raw.first, raw.count);
        const span = catalog.CallSpan{
            .first = try local(catalog.SlotId, raw.first),
            .count = std.math.cast(u32, raw.count) orelse return error.IndexTooLarge,
        };
        try out.writeInt(u32, @backingInt(span.first), .little);
        return out.writeInt(u32, span.count, .little);
    }
    const id = try local(T, raw);
    try out.writeInt(u32, @backingInt(id), .little);
}

// Match the host operand by field name. The catalog fixes the type and order.
fn operand(out: *Writer, comptime T: type, raw: anytype) !void {
    if (@typeInfo(T) == .@"enum") return writeField(out, T, raw);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Type| {
        const v = @field(raw, name);
        if (@typeInfo(Type) == .optional) {
            try out.writeByte(@intFromBool(v != null));
            if (v) |i| try writeField(out, @typeInfo(Type).optional.child, i);
        } else {
            try writeField(out, Type, v);
        }
    }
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
        .function, .binding => |i| try operand(out, catalog.SignatureId, i),
    }
}

fn interfaces(out: *Writer, program: d.Program) !void {
    if (program.operations != 0 and program.replies.len != 0) return error.InvalidImports;
    if (program.operations > std.math.maxInt(usize) / 4) return error.TooLarge;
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
            try operand(out, catalog.SlotId, pair[0]);
            try operand(out, catalog.SlotId, pair[1]);
        },
        .bit_at => |b| {
            try operand(out, catalog.SlotId, b.value);
            try out.writeByte(b.index);
        },
        .copy, .negate, .fresh, .read, .perform => |i| try operand(out, catalog.SlotId, i),
        .close => |c| try operand(out, catalog.CallClose, c),
        .handle => |h| try operand(out, catalog.CallHandle, h),
        .request => |r| try operand(out, catalog.CallRequest, r),
    }
}

fn blocks(out: *Writer, program: d.Program) !void {
    try out.writeInt(u64, program.blocks.len, .little);
    for (program.blocks) |b| {
        try operand(out, catalog.SignatureId, b.signature);
        try out.writeByte(@intFromBool(b.capture != null));
        if (b.capture) |capture| try sort(out, capture);
        try out.writeInt(u64, b.body.len, .little);
        try catalog.checkLocalSlots(b.first(), b.body.len);
        for (b.body) |op| try operation(out, op);
        try operand(out, catalog.SlotId, b.result);
        try out.writeByte(@intFromBool(b.branch != null));
        if (b.branch) |edge| try operand(out, catalog.CallBranch, edge);
    }
}

pub fn source(out: *Writer, program: d.Program) !void {
    try out.writeInt(u16, catalog.open_profile, .little);
    try interfaces(out, program);
    try blocks(out, program);
    try operand(out, catalog.BlockId, program.entry);
}

pub const domain = "Praxis/Open/1\x00";
pub const max_digest_bytes = std.math.maxInt(u64) / 8;

pub fn fields(contract: Contract) [4][]const u8 {
    return .{ contract.promise, contract.rules, contract.observations, contract.dependencies };
}

// Leave space for the buffered prefix in Writer and Sha256, even with
// nearly address-space-sized contract fields on 32-bit targets.
fn parts(bytes: []const u8) [2][]const u8 {
    const split = @min(bytes.len, std.math.maxInt(usize) / 2);
    return .{ bytes[0..split], bytes[split..] };
}

/// Write the binding preimage. source_len is the length of source for this program.
pub fn preimage(out: *Writer, program: d.Program, contract: Contract, source_len: u64) !void {
    try out.writeAll(domain);
    try out.writeInt(u64, source_len, .little);
    try source(out, program);
    for (fields(contract)) |field| {
        try out.writeInt(u64, field.len, .little);
        for (parts(field)) |part| try out.writeAll(part);
    }
}

pub fn ruleDigest(rules: []const u8) ![32]u8 {
    const size = std.math.add(usize, 2, rules.len) catch return error.TooLarge;
    if (size > max_digest_bytes - 16) return error.TooLarge;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(&envelope.prefix(.catalog, size));
    hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u16, catalog.open_profile)));
    for (parts(rules)) |part| hash.update(part);
    return hash.finalResult();
}

/// Write a runtime body with the supplied identities and dependency support.
pub fn body(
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
    try operand(out, catalog.BlockId, program.entry);
    try out.writeInt(u64, 0, .little);
    try out.writeInt(u64, support.len, .little);
    for (parts(support)) |part| try out.writeAll(part);
    try out.writeInt(u64, 1, .little);
    try operand(out, catalog.BlockId, program.entry);
}
