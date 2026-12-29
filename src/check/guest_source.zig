const std = @import("std");
const data = @import("praxis_data");
const envelope = data.envelope;
const d = data.context.calls;
const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

const wire = data.literal;
pub const Contract = wire.Contract;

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

pub fn sourceSize(program: d.Program, contract: Contract) !u64 {
    var count = Counter{};
    try wire.source(&count.writer, program);
    // The binding includes the domain and five length-prefixed strings.
    var total = wire.domain.len + @sizeOf(u64) + count.bytes;
    for (wire.fields(contract)) |field| total += @sizeOf(u64) + @as(u128, field.len);
    if (total > wire.max_digest_bytes) return error.TooLarge;
    return @intCast(count.bytes);
}

pub fn bind(program: d.Program, contract: Contract, source_len: u64) ![32]u8 {
    var scratch: [1024]u8 = undefined;
    var sink = Writer.Discarding.init(&.{});
    var hashed = sink.writer.hashed(Sha256.init(.{}), &scratch);
    const out = &hashed.writer;
    try wire.preimage(out, program, contract, source_len);
    try out.flush();
    return hashed.hasher.finalResult();
}

pub fn identity(issued: []const u8) @import("root.zig").Identity {
    const offset = envelope.header_size + 2;
    return .{ .binding = issued[offset..][0..32].*, .digest = issued[16..envelope.header_size].* };
}

pub fn runtimeSize(program: d.Program, contract: Contract, limit: usize) !usize {
    if (program.operations > limit / @sizeOf(u16)) return error.TooLarge;
    _ = std.math.add(usize, 2, contract.rules.len) catch return error.TooLarge;
    var count = Counter{};
    try wire.body(&count.writer, program, @splat(0), @splat(0), contract.dependencies);
    const total = @as(u128, envelope.header_size) + count.bytes;
    if (total > limit) return error.TooLarge;
    if (total > std.math.maxInt(usize) / 4) return error.OutOfMemory;
    if (16 + count.bytes > wire.max_digest_bytes) return error.TooLarge;
    return @intCast(total);
}

pub fn emit(
    bytes: []u8,
    program: d.Program,
    binding: [32]u8,
    contract: Contract,
) ![]const u8 {
    const rules = try wire.ruleDigest(contract.rules);
    const header = envelope.header_size;
    const size = bytes.len - header;
    bytes[0..16].* = envelope.prefix(.runtime, size);
    var out = Writer.fixed(bytes[header..]);
    try wire.body(&out, program, binding, rules, contract.dependencies);
    std.debug.assert(out.end == size);
    bytes[16..header].* = envelope.digest(bytes[0..16], bytes[header..]);
    return bytes;
}
