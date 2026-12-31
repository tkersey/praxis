//! Inert literal runtime decoding. All slices borrow the input. Keep it stable
//! while reading and discard a cursor after a read error. The reader checks
//! representation only. Admission must establish identity and resolve references.
const std = @import("std");
const catalog = @import("catalog.zig");
const envelope = @import("envelope.zig");
const d = @import("calls.zig");

pub const Table = struct { len: usize, reader: Reader };

pub const Block = struct {
    signature: catalog.SignatureId,
    capture: ?d.Sort,
    body: Table,
    result: catalog.SlotId,
    branch: ?catalog.CallBranch,
};

pub const Reader = struct {
    rest: []const u8,

    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.rest.len) return error.Malformed;
        const bytes = self.rest[0..n];
        self.rest = self.rest[n..];
        return bytes;
    }

    fn int(self: *Reader, comptime T: type) !T {
        const bytes = try self.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }

    fn expect(self: *Reader, comptime T: type, expected: T) !void {
        if (try self.int(T) != expected) return error.Malformed;
    }

    fn count(self: *Reader, limit: usize) !usize {
        const n = try self.int(u64);
        if (n > limit) return error.TooLarge;
        return @intCast(n);
    }

    fn flag(self: *Reader) !bool {
        return switch (try self.int(u8)) {
            0 => false,
            1 => true,
            else => error.Malformed,
        };
    }

    // Only the catalog's local IDs are non-exhaustive. Variant tags go through tag().
    fn local(self: *Reader, comptime Id: type) !Id {
        if (@typeInfo(Id).@"enum".mode != .nonexhaustive) @compileError("expected a local ID");
        return @fromBackingInt(try self.int(u32));
    }

    fn field(self: *Reader, comptime T: type) !T {
        if (T == bool) return self.flag();
        if (T == u32) return self.int(u32);
        if (T == catalog.CallSpan) {
            const first = try self.local(catalog.SlotId);
            const length = try self.int(u32);
            try catalog.checkLocalSlots(@backingInt(first), length);
            return .{ .first = first, .count = length };
        }
        return self.local(T);
    }

    fn operand(self: *Reader, comptime T: type) !T {
        const info = @typeInfo(T).@"struct";
        var value: T = undefined;
        inline for (info.field_names, info.field_types) |name, Field| {
            if (@typeInfo(Field) == .optional) {
                const Child = @typeInfo(Field).optional.child;
                @field(value, name) = if (try self.flag()) try self.field(Child) else null;
            } else {
                @field(value, name) = try self.field(Field);
            }
        }
        return value;
    }

    fn tag(self: *Reader, comptime T: type) !T {
        return std.enums.fromInt(T, try self.int(u16)) orelse error.Unsupported;
    }

    pub fn reply(self: *Reader) !d.ReplyKind {
        return switch (try self.tag(catalog.CallReply)) {
            .bit => .bit,
            .byte => .byte,
            .names => .names,
        };
    }

    fn sort(self: *Reader) !d.Sort {
        return switch (try self.tag(catalog.CallSort)) {
            .unit => .unit,
            .bit => .bit,
            .byte => .byte,
            .cell => .cell,
            .byte_cell => .byte_cell,
            .function => .{ .function = @backingInt(try self.local(catalog.SignatureId)) },
            .binding => .{ .binding = @backingInt(try self.local(catalog.SignatureId)) },
            .name => .name,
            .names => .names,
            .record => .{ .record = @backingInt(try self.local(catalog.ProductId)) },
            .natural => .natural,
            .natural_cell => .natural_cell,
        };
    }

    pub fn product(self: *Reader) !d.Product {
        return .{
            .left = try self.sort(),
            .right = try self.sort(),
        };
    }

    fn slot(self: *Reader) !d.Slot {
        return @backingInt(try self.local(catalog.SlotId));
    }

    // Copy scalar fields by name after the complete typed operand has been read.
    fn named(self: *Reader, comptime kind: catalog.CallOp, comptime T: type) !d.Op {
        const row = try self.operand(T);
        const Payload = @FieldType(d.Op, @tagName(kind));
        var payload: Payload = undefined;
        inline for (@typeInfo(Payload).@"struct".field_names) |name| {
            const value = @field(row, name);
            @field(payload, name) = if (@typeInfo(@TypeOf(value)) == .@"enum")
                @backingInt(value)
            else
                value;
        }
        return @unionInit(d.Op, @tagName(kind), payload);
    }

    pub fn op(self: *Reader) !d.Op {
        return switch (try self.tag(catalog.CallOp)) {
            .literal => .{ .literal = try self.flag() },
            .byte => .{ .byte = try self.int(u8) },
            .zero => .zero,
            .prepend => try self.named(.prepend, catalog.CallPrepend),
            inline .increment, .pred0, .is_zero, .odd => |k| @unionInit(
                d.Op,
                @tagName(k),
                try self.slot(),
            ),
            .bit_at => .{ .bit_at = .{
                .value = try self.slot(),
                .index = std.math.cast(u3, try self.int(u8)) orelse return error.Malformed,
            } },
            inline .copy, .negate, .fresh, .read, .perform, .observe => |k| @unionInit(
                d.Op,
                @tagName(k),
                try self.slot(),
            ),
            inline .add_bytes, .both, .xor_bits, .write, .call, .same_name => |k| @unionInit(
                d.Op,
                @tagName(k),
                .{ try self.slot(), try self.slot() },
            ),
            .require_true => .{ .require_true = try self.slot() },
            .pick_name => try self.named(.pick_name, catalog.CallPickName),
            .pair => try self.named(.pair, catalog.CallPair),
            .project => try self.named(.project, catalog.CallProject),
            .interpret => try self.named(.interpret, catalog.CallInterpret),
            .close => blk: {
                const c = try self.operand(catalog.CallClose);
                break :blk .{ .close = .{
                    .block = @backingInt(c.block),
                    .capture = if (c.capture) |id| @backingInt(id) else null,
                } };
            },
            .handle => blk: {
                const h = try self.operand(catalog.CallHandle);
                break :blk .{ .handle = .{
                    .body = @backingInt(h.body),
                    .argument = @backingInt(h.argument),
                    .clause = @backingInt(h.clause),
                    .on_return = if (h.on_return) |id| @backingInt(id) else null,
                    .allow_shallow = h.allow_shallow,
                    .successors = if (h.successors) |s| .{
                        .first = @backingInt(s.first),
                        .count = s.count,
                    } else null,
                } };
            },
            .request, .request_performer => |kind| blk: {
                const r = try self.operand(catalog.CallRequest);
                if (kind == .request_performer and !r.repeatable) return error.OneShot;
                break :blk .{ .request = .{
                    .site = @backingInt(r.site),
                    .payload = @backingInt(r.payload),
                    .repeatable = r.repeatable,
                    .successor_target = if (kind == .request_performer) .performer else .ambient,
                    .computation = if (r.computation) |id| @backingInt(id) else null,
                    .nested = if (r.nested) |id| @backingInt(id) else null,
                } };
            },
        };
    }

    pub fn signature(self: *Reader) !d.Signature {
        return .{
            .input = try self.sort(),
            .output = try self.sort(),
            .requests = try self.flag(),
            .performs = try self.flag(),
            .perform_result = try self.reply(),
        };
    }

    pub fn block(self: *Reader, limit: usize) !Block {
        const sig = try self.local(catalog.SignatureId);
        const capture = if (try self.flag()) try self.sort() else null;
        const length = try self.count(limit);
        try catalog.checkLocalSlots(if (capture == null) 1 else 2, length);
        const start = self.rest;
        for (0..length) |_| _ = try self.op();
        const body = self.table(start, length);
        return .{
            .signature = sig,
            .capture = capture,
            .body = body,
            .result = try self.local(catalog.SlotId),
            .branch = if (try self.flag()) try self.operand(catalog.CallBranch) else null,
        };
    }

    fn table(self: Reader, start: []const u8, len: usize) Table {
        return .{ .len = len, .reader = .{ .rest = start[0 .. start.len - self.rest.len] } };
    }
};

pub const Header = struct {
    digest: [32]u8,
    binding: [32]u8,
    rest: []const u8,
};

/// Inspect the envelope and profile before walking any variable-length fields.
pub fn header(bytes: []const u8, max_bytes: usize) !Header {
    if (bytes.len > max_bytes) return error.TooLarge;
    if (bytes.len > @import("literal.zig").max_digest_bytes + 32) return error.TooLarge;
    const digest = try envelope.verify(.runtime, bytes);
    var r: Reader = .{ .rest = bytes[envelope.header_size..] };
    if (try r.int(u16) != catalog.open_profile) return error.Unsupported;
    const binding = try r.take(32);
    return .{ .digest = digest, .binding = binding[0..32].*, .rest = r.rest };
}

pub const Limits = struct {
    products: usize = 0,
    signatures: usize,
    imports: usize,
    blocks: usize,
    operations: usize,
    max_bytes: usize,
};

pub const Tables = struct {
    products: Table,
    signatures: Table,
    replies: Table,
    all_bit_replies: bool,
    blocks: Table,
    entry: catalog.BlockId,
};

/// Read the remainder of a literal runtime. Each table cursor spans only its own rows.
pub fn tables(rest: []const u8, limits: Limits) !Tables {
    if (rest.len > limits.max_bytes) return error.TooLarge;
    var r: Reader = .{ .rest = rest };
    try r.expect(u16, @backingInt(catalog.Kind.catalog));
    try r.expect(u16, catalog.version);
    try r.expect(u16, catalog.open_profile);
    _ = try r.take(32);
    const product_count = try r.count(limits.products);
    const product_start = r.rest;
    for (0..product_count) |_| _ = try r.product();
    const products = r.table(product_start, product_count);
    const sig_count = try r.count(limits.signatures);
    const signature_start = r.rest;
    for (0..sig_count) |_| _ = try r.signature();
    const signatures = r.table(signature_start, sig_count);
    const imports = try r.count(limits.imports);
    const reply_start = r.rest;
    var all_bits = true;
    for (0..imports) |_| {
        if (try r.reply() != .bit) all_bits = false;
    }
    const replies = r.table(reply_start, imports);
    try r.expect(u64, 0);
    const block_count = try r.count(limits.blocks);
    const block_start = r.rest;
    var remaining = limits.operations;
    for (0..block_count) |_| remaining -= (try r.block(remaining)).body.len;
    const blocks = r.table(block_start, block_count);
    try r.expect(u64, 0);
    try r.expect(u64, 1);
    try r.expect(u16, @backingInt(catalog.CallBody.literal));
    try r.expect(u64, 1);
    const entry = try r.local(catalog.BlockId);
    try r.expect(u64, 0);
    _ = try r.take(try r.count(limits.max_bytes));
    try r.expect(u64, 1);
    if (try r.local(catalog.BlockId) != entry or r.rest.len != 0) return error.Malformed;
    return .{
        .products = products,
        .signatures = signatures,
        .replies = replies,
        .all_bit_replies = all_bits,
        .blocks = blocks,
        .entry = entry,
    };
}
