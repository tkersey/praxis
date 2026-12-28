const std = @import("std");
const catalog = @import("catalog.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const header_size = 48;

pub fn prefix(kind: catalog.Kind, body_size: usize) [16]u8 {
    var bytes: [16]u8 = undefined;
    @memcpy(bytes[0..4], "PRAX");
    std.mem.writeInt(u16, bytes[4..6], catalog.version, .little);
    std.mem.writeInt(u16, bytes[6..8], @backingInt(kind), .little);
    std.mem.writeInt(u64, bytes[8..16], body_size, .little);
    return bytes;
}

pub fn digest(start: *const [16]u8, body: []const u8) [32]u8 {
    var hash = Sha256.init(.{});
    hash.update(start);
    hash.update(body);
    return hash.finalResult();
}

pub fn verify(kind: catalog.Kind, bytes: []const u8) ![32]u8 {
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], "PRAX")) return error.Malformed;
    if (std.mem.readInt(u16, bytes[4..6], .little) != catalog.version) return error.Unsupported;
    if (std.mem.readInt(u16, bytes[6..8], .little) != @backingInt(kind)) return error.WrongKind;
    const body_size = bytes.len - header_size;
    if (std.mem.readInt(u64, bytes[8..16], .little) != body_size) return error.Malformed;
    const actual = digest(bytes[0..16], bytes[header_size..]);
    if (!std.mem.eql(u8, bytes[16..header_size], &actual)) return error.BadDigest;
    std.debug.assert(std.mem.eql(u8, bytes[0..16], &prefix(kind, body_size)));
    std.debug.assert(std.mem.eql(u8, bytes[16..header_size], &actual));
    return actual;
}
