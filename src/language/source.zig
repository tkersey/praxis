const std = @import("std");
const d = @import("praxis_data");
const l = @import("root.zig");
const law = @import("law");
const header = d.envelope.header_size;
const fixed = header + 15;

comptime {
    for (.{ l.Profile, l.Op }, .{ d.catalog.Protocol, d.catalog.BooleanOp }) |Local, Wire| {
        if (std.enums.values(Local).len != std.enums.values(Wire).len)
            @compileError("incomplete finite source catalog");
        for (std.enums.values(Local)) |tag| {
            if (@backingInt(tag) != @backingInt(@field(Wire, @tagName(tag))))
                @compileError("finite source tag changed");
        }
    }
}

pub const Source = struct {
    term: l.Term,
    promise: l.Promise,

    pub const max_size = fixed + 2 * law.max_ops;

    pub fn init(term: l.Term, promise: l.Promise) !Source {
        try term.validate();
        return .{ .term = term, .promise = promise };
    }

    pub fn freeze(self: Source, buffer: []u8) ![]const u8 {
        try self.term.validate();
        const len = fixed + 2 * @as(usize, self.term.len);
        if (buffer.len < len) return error.ShortOutput;
        const out = buffer[0..len];
        const body = out[header..];
        const start = d.envelope.prefix(.source, body.len);
        std.mem.writeInt(u16, body[0..2], d.catalog.finite_profile, .little);
        std.mem.writeInt(u16, body[2..4], @backingInt(d.catalog.SourceForm.boolean), .little);
        std.mem.writeInt(u16, body[4..6], @backingInt(self.promise.profile), .little);
        body[6] = self.promise.visible;
        std.mem.writeInt(u64, body[7..15], self.term.len, .little);
        for (self.term.code[0..self.term.len], 0..) |op, i| {
            std.mem.writeInt(u16, out[fixed + i * 2 ..][0..2], @backingInt(op), .little);
        }
        @memcpy(out[0..16], &start);
        @memcpy(out[16..header], &d.envelope.digest(&start, body));
        return out;
    }

    pub fn restore(bytes: []const u8) !Source {
        if (bytes.len < fixed or bytes.len > max_size) return error.Malformed;
        _ = try d.envelope.verify(.source, bytes);
        const body = bytes[header..];
        if (std.mem.readInt(u16, body[0..2], .little) != d.catalog.finite_profile or
            std.mem.readInt(u16, body[2..4], .little) != @backingInt(d.catalog.SourceForm.boolean))
            return error.Unsupported;
        const protocol = std.mem.readInt(u16, body[4..6], .little);
        const profile = std.enums.fromInt(l.Profile, protocol) orelse return error.Unsupported;
        if (body[6] > 3) return error.InvalidVisibility;
        const count = std.mem.readInt(u64, body[7..15], .little);
        if (count > law.max_ops or bytes.len != fixed + 2 * count) return error.Malformed;
        var term = l.Term{ .len = @intCast(count) };
        for (term.code[0..term.len], 0..) |*op, i| {
            const code = std.mem.readInt(u16, bytes[fixed + i * 2 ..][0..2], .little);
            op.* = std.enums.fromInt(l.Op, code) orelse return error.Unsupported;
        }
        return init(term, .{ .profile = profile, .visible = @intCast(body[6]) });
    }
};
