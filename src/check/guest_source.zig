const std = @import("std");
const data = @import("praxis_data");
const envelope = data.envelope;
const d = data.context.calls;
const Writer = std.Io.Writer;
const Sha256 = std.crypto.hash.sha2.Sha256;

const wire = data.literal;
pub const Contract = wire.Contract;

pub const sourceSize = wire.sourceSize;

pub fn bind(program: d.Program, contract: Contract) ![32]u8 {
    var scratch: [1024]u8 = undefined;
    var sink = Writer.Discarding.init(&.{});
    var hashed = sink.writer.hashed(Sha256.init(.{}), &scratch);
    const out = &hashed.writer;
    try wire.preimage(out, program, contract);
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
    const size = try wire.bodySize(program, contract.dependencies);
    const total = @as(u128, envelope.header_size) + size;
    if (total > limit) return error.TooLarge;
    if (total > std.math.maxInt(usize) / 4) return error.OutOfMemory;
    try wire.checkBodySize(size);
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
