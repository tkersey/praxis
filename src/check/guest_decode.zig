const std = @import("std");
const data = @import("praxis_data");
const wire = data.literal_reader;
const d = data.context.calls;
const Limits = @import("context.zig").Limits;
const Identity = @import("root.zig").Identity;

pub const Program = struct {
    products: List(d.Product),
    signatures: List(d.Signature),
    replies: List(d.ReplyKind),
    blocks: List(Block),
    operations: usize = 0,
    entry: usize,

    pub fn from(source: d.Program) Program {
        return .{
            .products = .from(source.products),
            .signatures = .from(source.signatures),
            .replies = .from(source.replies),
            .blocks = .from(source.blocks),
            .operations = source.operations,
            .entry = source.entry,
        };
    }
};

pub const Block = struct {
    signature: usize,
    capture: ?d.Sort,
    body: List(d.Op),
    result: usize,
    branch: @FieldType(d.Block, "branch"),

    pub fn first(b: Block) usize {
        return if (b.capture == null) 1 else 2;
    }

    pub fn from(b: d.Block) Block {
        return .{
            .signature = b.signature,
            .capture = b.capture,
            .body = .from(b.body),
            .result = b.result,
            .branch = b.branch,
        };
    }

    fn readRow(reader: *wire.Reader) !Block {
        const b = try reader.block(std.math.maxInt(usize));
        return .{
            .signature = @backingInt(b.signature),
            .capture = b.capture,
            .body = .encoded(b.body),
            .result = @backingInt(b.result),
            .branch = if (b.branch) |edge| .{
                .when = @backingInt(edge.when),
                .target = @backingInt(edge.target),
            } else null,
        };
    }
};

fn List(comptime T: type) type {
    const Item = if (T == Block) d.Block else T;
    return struct {
        len: usize,
        items: ?[]const Item = null,
        reader: wire.Reader = .{ .rest = &.{} },

        fn from(items: []const Item) @This() {
            return .{ .len = items.len, .items = items };
        }

        fn encoded(table: wire.Table) @This() {
            return .{ .len = table.len, .reader = table.reader };
        }

        pub fn take(self: *@This()) T {
            std.debug.assert(self.len > 0);
            self.len -= 1;
            if (self.items) |items| {
                self.items = items[1..];
                return if (T == Block) Block.from(items[0]) else items[0];
            }
            // read has walked every row and nested operation with these same
            // parsers. The caller keeps the bytes stable until admission returns.
            return (switch (T) {
                d.Product => self.reader.product(),
                d.Signature => self.reader.signature(),
                d.ReplyKind => self.reader.reply(),
                Block => Block.readRow(&self.reader),
                d.Op => self.reader.op(),
                else => @compileError("unknown runtime table"),
            }) catch |err| std.debug.panic("runtime row changed: {s}", .{@errorName(err)});
        }

        pub fn at(self: @This(), i: usize) T {
            std.debug.assert(i < self.len);
            if (self.items) |items| {
                return if (T == Block) Block.from(items[i]) else items[i];
            }
            var row = self;
            if (T == d.ReplyKind) {
                // Each validated reply is exactly one u16 tag.
                row.reader.rest = row.reader.rest[i * @sizeOf(u16) ..];
            } else {
                for (0..i) |_| _ = row.take();
            }
            return row.take();
        }
    };
}

pub fn read(bytes: []const u8, expected: Identity, limits: Limits) !Program {
    const header = try wire.header(bytes, limits.max_bytes);
    if (!expected.eql(.{ .digest = header.digest, .binding = header.binding }))
        return error.IdentityMismatch;
    const tables = wire.tables(header.rest, .{
        .products = limits.products,
        .signatures = limits.signatures,
        .imports = limits.imports,
        .blocks = limits.blocks,
        .operations = limits.operations,
        .max_bytes = limits.max_bytes,
    }) catch |err| switch (err) {
        error.IndexTooLarge => return error.InvalidSlot,
        else => |e| return e,
    };
    return .{
        .products = .encoded(tables.products),
        .signatures = .encoded(tables.signatures),
        .operations = if (tables.all_bit_replies) tables.replies.len else 0,
        .replies = if (tables.all_bit_replies) .from(&.{}) else .encoded(tables.replies),
        .blocks = .encoded(tables.blocks),
        .entry = @backingInt(tables.entry),
    };
}
