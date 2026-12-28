const std = @import("std");
const d = @import("praxis_data").context.calls;
const Allocator = std.mem.Allocator;
const Sort = d.Sort;

const Storage = struct {
    alloc: Allocator,
    entry: usize,
    operations: usize,
    blocks: []d.Block,
    ops: []d.Op,
};

pub const Limits = struct {
    signatures: usize = 1 << 20,
    blocks: usize = 1 << 20,
    operations: usize = 1 << 22,
    imports: usize = 1 << 20,
};

pub const CheckedProgram = opaque {
    fn storage(self: *const CheckedProgram) *const Storage {
        return @ptrCast(@alignCast(self));
    }

    pub fn deinit(self: *const CheckedProgram) void {
        const s = self.storage();
        s.alloc.free(s.ops);
        s.alloc.free(s.blocks);
        s.alloc.destroy(s);
    }

    pub fn entry(self: *const CheckedProgram) usize {
        return self.storage().entry;
    }

    pub fn imports(self: *const CheckedProgram) usize {
        return self.storage().operations;
    }

    pub fn block(self: *const CheckedProgram, index: usize) ?d.Block {
        const blocks = self.storage().blocks;
        return if (index < blocks.len) blocks[index] else null;
    }

    pub fn admit(alloc: Allocator, source: d.Program, limits: Limits) !*const CheckedProgram {
        if (source.signatures.len > limits.signatures or source.blocks.len > limits.blocks) {
            return error.TooLarge;
        }
        if (source.operations > limits.imports) return error.TooLarge;
        if (source.entry >= source.blocks.len) return error.InvalidEntry;
        for (source.signatures) |sig| {
            try valid(source, sig.input);
            try valid(source, sig.output);
        }
        var count: usize = 0;
        var width: usize = 0;
        for (source.blocks) |b| {
            if (b.signature >= source.signatures.len) return error.InvalidSignature;
            if (b.capture) |sort| try valid(source, sort);
            if (b.body.len > limits.operations - count) return error.TooLarge;
            count += b.body.len;
            width = @max(
                width,
                std.math.add(usize, b.first(), b.body.len) catch return error.TooLarge,
            );
        }
        const root = source.blocks[source.entry];
        const sig = source.signatures[root.signature];
        if (root.capture != null or sig.input != .bit or sig.output != .bit) {
            return error.InvalidEntry;
        }

        const result = try alloc.create(Storage);
        errdefer alloc.destroy(result);
        const blocks = try alloc.dupe(d.Block, source.blocks);
        errdefer alloc.free(blocks);
        const ops = try alloc.alloc(d.Op, count);
        errdefer alloc.free(ops);
        try checkBlocks(alloc, source, width, blocks, ops);
        result.* = .{
            .alloc = alloc,
            .entry = source.entry,
            .operations = source.operations,
            .blocks = blocks,
            .ops = ops,
        };
        return @ptrCast(result);
    }

    fn checkBlocks(
        alloc: Allocator,
        source: d.Program,
        width: usize,
        blocks: []d.Block,
        ops: []d.Op,
    ) !void {
        const slots = try alloc.alloc(Sort, width);
        defer alloc.free(slots);
        var pos: usize = 0;
        for (blocks) |*b| {
            const signature = source.signatures[b.signature];
            slots[0] = signature.input;
            if (b.capture) |sort| slots[1] = sort;
            for (b.body, b.first()..) |op, i| {
                slots[i] = try infer(source, slots[0..i], op, signature.requests);
            }
            try require(slots[0 .. b.first() + b.body.len], b.result, signature.output);
            if (b.branch) |edge| {
                try require(slots[0 .. b.first() + b.body.len], edge.when, .bit);
                if (edge.target >= source.blocks.len) return error.InvalidTarget;
                const target = source.blocks[edge.target];
                if (!std.meta.eql(target.capture, b.capture)) return error.InvalidCapture;
                const next = source.signatures[target.signature];
                if (next.requests and !signature.requests) return error.UndeclaredEffect;
                if (!std.meta.eql(next.input, signature.output) or
                    !std.meta.eql(next.output, signature.output))
                {
                    return error.WrongSort;
                }
            }
            const body = ops[pos..][0..b.body.len];
            @memcpy(body, b.body);
            pos += body.len;
            b.body = body;
        }
    }
};

fn valid(source: d.Program, sort: Sort) !void {
    switch (sort) {
        .function, .binding => |i| if (i >= source.signatures.len) return error.InvalidSignature,
        .unit, .bit, .cell => {},
    }
}

fn contents(location: Sort) !Sort {
    return switch (location) {
        .cell => .bit,
        .binding => |i| .{ .function = i },
        else => error.WrongSort,
    };
}

fn at(slots: []const Sort, i: usize) !Sort {
    return if (i < slots.len) slots[i] else error.InvalidSlot;
}

fn require(slots: []const Sort, i: usize, sort: Sort) !void {
    if (!std.meta.eql(try at(slots, i), sort)) return error.WrongSort;
}

fn infer(source: d.Program, slots: []const Sort, op: d.Op, requests: bool) !Sort {
    switch (op) {
        .literal => return .bit,
        .copy => |i| return at(slots, i),
        .negate => |i| {
            try require(slots, i, .bit);
            return .bit;
        },
        .both, .xor_bits => |pair| {
            for ([_]usize{ pair[0], pair[1] }) |i| try require(slots, i, .bit);
            return .bit;
        },
        .fresh => |i| return switch (try at(slots, i)) {
            .bit => .cell,
            .function => |sig| .{ .binding = sig },
            else => error.WrongSort,
        },
        .read => |i| return contents(try at(slots, i)),
        .write => |pair| {
            const location = try at(slots, pair[0]);
            try require(slots, pair[1], try contents(location));
            return .unit;
        },
        .close => |closure| {
            if (closure.block >= source.blocks.len) return error.InvalidTarget;
            const target = source.blocks[closure.block];
            if (target.capture) |sort| {
                try require(slots, closure.capture orelse return error.InvalidCapture, sort);
            } else if (closure.capture != null) return error.InvalidCapture;
            return .{ .function = target.signature };
        },
        .call => |pair| {
            const callee = try at(slots, pair[0]);
            if (callee != .function) return error.WrongSort;
            const signature = source.signatures[callee.function];
            if (signature.requests and !requests) return error.UndeclaredEffect;
            try require(slots, pair[1], signature.input);
            return signature.output;
        },
        .request => |r| {
            if (!requests) return error.UndeclaredEffect;
            if (r.site >= source.operations) return error.InvalidSite;
            try require(slots, r.payload, .bit);
            return .bit;
        },
    }
}
