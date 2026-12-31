const std = @import("std");
const catalog = @import("praxis_data").catalog;
const d = @import("praxis_data").context.calls;
const Allocator = std.mem.Allocator;
const Sort = d.Sort;
const literal = @import("guest_source.zig");
const decode = @import("guest_decode.zig");
const Identity = @import("root.zig").Identity;
pub const trial_cut = @import("trial_cut.zig");

const Fixed = std.heap.FixedBufferAllocator;
const Arena = std.heap.ArenaAllocator;

fn fixedCursor(alloc: Allocator) Allocator.Error!usize {
    var empty = Fixed.init(&.{});
    const request = alloc.vtable.alloc;
    if (request != Fixed.alloc and request != empty.threadSafeAllocator().vtable.alloc) return 0;
    const space: *Fixed = @ptrCast(@alignCast(alloc.ptr));
    if (request != Fixed.alloc) return space.buffer.len;
    // Fixed.free and Fixed.resize check ownership using the end of the entire buffer.
    if (space.buffer.len > std.math.maxInt(usize) - @intFromPtr(space.buffer.ptr)) {
        return error.OutOfMemory;
    }
    return space.end_index;
}

const Node = std.meta.Child(std.meta.Child(@FieldType(Arena.State, "used_list")));

fn extend(child: Allocator, cursor: usize, node: *Node, mark: usize, bytes: usize) bool {
    const old: usize = @bitCast(node.size);
    const end = @sizeOf(Node) + @as(u128, mark) + bytes;
    if (end <= old) return true;
    const size = std.math.cast(usize, std.mem.alignForward(u128, end, 2)) orelse return false;
    if (child.vtable.alloc == Fixed.alloc) {
        if (size - old > std.math.maxInt(usize) - cursor) return false;
    }
    const memory: [*]u8 = @ptrCast(node);
    if (!child.rawResize(memory[0..old], .of(Node), size, @returnAddress())) return false;
    node.size = @bitCast(size);
    return true;
}

fn acquire(arena: *Arena, cursor: usize, bytes: usize) Allocator.Error!*Node {
    const child = arena.child_allocator;
    var link = &arena.state.free_list;
    while (link.*) |node| : (link = &node.next) {
        if (extend(child, cursor, node, 0, bytes)) {
            link.* = node.next;
            return node;
        }
    }
    const size = std.mem.alignForward(usize, @sizeOf(Node) + bytes, 2);
    const padding = if (child.vtable.alloc == Fixed.alloc) blk: {
        const fixed: *Fixed = @ptrCast(@alignCast(child.ptr));
        if (size > fixed.buffer.len - cursor) return error.OutOfMemory;
        break :blk std.mem.alignPointerOffset(fixed.buffer.ptr + cursor, @alignOf(Node)) orelse
            return error.OutOfMemory;
    } else @alignOf(Node) - 1;
    if (size + padding > std.math.maxInt(usize) - cursor) return error.OutOfMemory;
    const ptr = child.rawAlloc(size, .of(Node), @returnAddress()) orelse return error.OutOfMemory;
    const node: *Node = @ptrCast(@alignCast(ptr));
    node.size = @bitCast(size);
    return node;
}

fn arenaBytes(arena: *Arena, bytes: usize) Allocator.Error![]u8 {
    const child = arena.child_allocator;
    const cursor = try fixedCursor(child);
    const head = arena.state.used_list;
    if (head == null or !extend(child, cursor, head.?, head.?.end_index, bytes)) {
        const node = try acquire(arena, cursor, bytes);
        node.end_index = 0;
        node.next = head;
        arena.state.used_list = node;
    }
    return arena.allocator().alloc(u8, bytes);
}

const max_reservation = std.math.maxInt(usize) / 4;

fn allocate(alloc: Allocator, bytes: usize) Allocator.Error![]u8 {
    const max = std.math.maxInt(usize);
    if (bytes == 0) return alloc.alloc(u8, 0);
    if (bytes > max_reservation) return error.OutOfMemory;
    var empty = Arena.init(alloc);
    if (alloc.vtable.alloc == empty.allocator().vtable.alloc) {
        return arenaBytes(@ptrCast(@alignCast(alloc.ptr)), bytes);
    }
    if (bytes > max - try fixedCursor(alloc)) return error.OutOfMemory;
    return alloc.alloc(u8, bytes);
}

pub fn reserve(alloc: Allocator, slices: anytype) ![]u8 {
    comptime var alignment = @alignOf(std.meta.Child(@TypeOf(slices[0][0].*)));
    var bytes: usize = alignment - 1;
    inline for (slices) |part| {
        const T = std.meta.Child(@TypeOf(part[0].*));
        if (@alignOf(T) > alignment) @compileError("reserve in descending alignment order");
        alignment = @alignOf(T);
        const size = std.math.mul(usize, @sizeOf(T), part[1]) catch return error.OutOfMemory;
        bytes = std.math.add(usize, bytes, size) catch return error.OutOfMemory;
    }
    const memory = try allocate(alloc, bytes);
    errdefer alloc.free(memory);
    var space = Fixed.init(memory);
    inline for (slices) |part| {
        const T = std.meta.Child(@TypeOf(part[0].*));
        part[0].* = try space.allocator().alloc(T, part[1]);
    }
    return memory;
}

const Storage = struct {
    alloc: Allocator,
    memory: []u8,
    entry: usize,
    products: []d.Product,
    signatures: []d.Signature,
    import_count: usize,
    replies: ?[*]const d.ReplyKind,
    blocks: []d.Block,
    has_records: bool,
    evidence: union(enum) { none, bound: [32]u8, issued: []const u8 },

    fn create(
        alloc: Allocator,
        input: decode.Program,
        layout: CheckedProgram.Layout,
        stored: usize,
        image_len: usize,
    ) !struct { owner: *Storage, image: []u8 } {
        var owner: []Storage = undefined;
        var products: []d.Product = undefined;
        var signatures: []d.Signature = undefined;
        var blocks: []d.Block = undefined;
        var ops: []d.Op = undefined;
        var image: []u8 = undefined;
        var replies: []d.ReplyKind = undefined;
        const memory = try reserve(alloc, .{
            .{ &owner, 1 },
            .{ &products, input.products.len },
            .{ &signatures, input.signatures.len },
            .{ &blocks, input.blocks.len },
            .{ &ops, layout.ops },
            .{ &image, image_len },
            .{ &replies, stored },
        });
        var source = input;
        for (products) |*product| product.* = source.products.take();
        for (signatures) |*sig| sig.* = source.signatures.take();
        var has_records = products.len != 0;
        if (source.operations != 0) {
            @memset(replies, .bit);
        } else {
            for (replies) |*reply| {
                reply.* = source.replies.take();
                if (reply.* == .names) has_records = true;
            }
        }
        var pos: usize = 0;
        for (blocks) |*dest| {
            var b = source.blocks.take();
            const body = ops[pos..][0..b.body.len];
            for (body) |*op| {
                op.* = b.body.take();
                if (op.* == .zero) has_records = true;
            }
            dest.* = .{
                .signature = b.signature,
                .capture = b.capture,
                .body = body,
                .result = b.result,
                .branch = b.branch,
            };
            pos += body.len;
        }
        const entry_input = signatures[blocks[source.entry].signature].input;
        owner[0] = .{
            .alloc = alloc,
            .memory = memory,
            .entry = source.entry,
            .products = products,
            .signatures = signatures,
            .import_count = layout.replies,
            .replies = if (replies.len == 0) null else replies.ptr,
            .blocks = blocks,
            .has_records = has_records or entry_input == .names,
            .evidence = .none,
        };
        return .{ .owner = &owner[0], .image = image };
    }
};

pub fn admit(
    alloc: Allocator,
    bytes: []const u8,
    expected: Identity,
    limits: Limits,
) !*const CheckedProgram {
    const source = try decode.read(bytes, expected, limits);
    const layout = CheckedProgram.validate(source, limits, true) catch |err| switch (err) {
        error.IndexTooLarge => return error.InvalidSlot,
        else => |e| return e,
    };
    const buffer = try Storage.create(alloc, source, layout, source.replies.len, bytes.len);
    @memcpy(buffer.image, bytes);
    buffer.owner.evidence = .{ .issued = buffer.image };
    return @ptrCast(buffer.owner);
}

pub const Limits = struct {
    products: usize = 1 << 20,
    signatures: usize = 1 << 20,
    blocks: usize = 1 << 20,
    operations: usize = 1 << 22,
    imports: usize = 1 << 20,
    max_bytes: usize = 64 << 20,
};

pub const CheckedProgram = opaque {
    pub const Contract = literal.Contract;
    pub const Runtime = struct { bytes: []const u8, identity: Identity };
    fn storage(self: *const CheckedProgram) *const Storage {
        return @ptrCast(@alignCast(self));
    }

    pub fn deinit(self: *const CheckedProgram) void {
        const s = self.storage();
        s.alloc.free(s.memory);
    }

    pub fn entry(self: *const CheckedProgram) usize {
        return self.storage().entry;
    }

    pub fn imports(self: *const CheckedProgram) usize {
        return self.storage().import_count;
    }

    pub fn replyKind(self: *const CheckedProgram, site: usize) ?d.ReplyKind {
        const s = self.storage();
        if (site >= s.import_count) return null;
        return if (s.replies) |kinds| kinds[site] else .bit;
    }

    pub fn block(self: *const CheckedProgram, index: usize) ?d.Block {
        return (self.blockRef(index) orelse return null).*;
    }

    pub fn blockRef(self: *const CheckedProgram, index: usize) ?*const d.Block {
        const blocks = self.storage().blocks;
        return if (index < blocks.len) &blocks[index] else null;
    }

    pub fn blockCount(self: *const CheckedProgram) usize {
        return self.storage().blocks.len;
    }

    pub fn product(self: *const CheckedProgram, index: usize) ?d.Product {
        const products = self.storage().products;
        return if (index < products.len) products[index] else null;
    }

    pub fn usesRecords(self: *const CheckedProgram) bool {
        return self.storage().has_records;
    }

    pub fn signature(self: *const CheckedProgram, index: usize) ?d.Signature {
        const signatures = self.storage().signatures;
        return if (index < signatures.len) signatures[index] else null;
    }

    pub const SlotCursor = struct {
        slots: Slots,
        body: @FieldType(decode.Block, "body"),
        sig: d.Signature,
        next_slot: usize = 0,

        pub fn next(self: *SlotCursor) !?Sort {
            const first = self.slots.block.first();
            const i = self.next_slot;
            if (i < first) {
                self.next_slot += 1;
                return if (i == 0) self.sig.input else self.slots.block.capture.?;
            }
            if (self.body.len == 0) return null;
            self.next_slot += 1;
            const op = self.body.take();
            const sort = try infer(self.slots.program, &self.slots, op, self.sig);
            self.slots.append(sort);
            return sort;
        }
    };

    fn asDecodeProgram(self: *const CheckedProgram) decode.Program {
        const owner = self.storage();
        return decode.Program.from(.{
            .blocks = owner.blocks,
            .entry = owner.entry,
            .operations = if (owner.replies == null) owner.import_count else 0,
            .replies = if (owner.replies) |p| p[0..owner.import_count] else &.{},
            .products = owner.products,
            .signatures = owner.signatures,
        });
    }

    pub fn slotCursor(self: *const CheckedProgram, block_index: usize) ?SlotCursor {
        const b = self.block(block_index) orelse return null;
        const input = self.asDecodeProgram();
        const sig = input.signatures.at(b.signature);
        const decoded = decode.Block.from(b);
        return .{
            .slots = Slots.init(input, decoded, sig.input, null),
            .body = decoded.body,
            .sig = sig,
        };
    }

    pub fn slotSorts(self: *const CheckedProgram, block_index: usize, dest: []Sort) !void {
        const b = self.block(block_index) orelse return error.InvalidTarget;
        if (dest.len != b.first() + b.body.len) return error.WrongWidth;
        const input = self.asDecodeProgram();
        const sig = input.signatures.at(b.signature);
        const decoded = decode.Block.from(b);
        var cursor: SlotCursor = .{
            .slots = Slots.init(input, decoded, sig.input, dest),
            .body = decoded.body,
            .sig = sig,
            .next_slot = b.first(),
        };
        while (try cursor.next()) |_| {}
    }

    pub fn admit(alloc: Allocator, source: d.Program, limits: Limits) !*const CheckedProgram {
        return init(alloc, source, limits, .plain, {});
    }

    pub fn admitBound(
        alloc: Allocator,
        source: d.Program,
        limits: Limits,
        contract: Contract,
    ) !*const CheckedProgram {
        return init(alloc, source, limits, .bound, contract);
    }

    pub fn binding(self: *const CheckedProgram) ?[32]u8 {
        return switch (self.storage().evidence) {
            .none => null,
            .bound => |id| id,
            .issued => |bytes| literal.identity(bytes).binding,
        };
    }

    pub fn issueRuntime(
        alloc: Allocator,
        source: d.Program,
        limits: Limits,
        contract: Contract,
        max_bytes: usize,
    ) !*const CheckedProgram {
        return init(alloc, source, limits, .issued, .{
            .contract = contract,
            .max_bytes = max_bytes,
        });
    }

    pub fn runtime(self: *const CheckedProgram) ?Runtime {
        const evidence = self.storage().evidence;
        if (evidence != .issued) return null;
        const bytes = evidence.issued;
        return .{ .bytes = bytes, .identity = literal.identity(bytes) };
    }

    pub fn verifyRuntime(self: *const CheckedProgram, bytes: []const u8, expected: Identity) !void {
        const image = self.runtime() orelse return error.NoRuntime;
        if (!expected.eql(image.identity) or !std.mem.eql(u8, bytes, image.bytes))
            return error.IdentityMismatch;
    }

    const Layout = struct { ops: usize, replies: usize };

    fn validate(source: decode.Program, limits: Limits, comptime literal_profile: bool) !Layout {
        if (source.signatures.len > limits.signatures or source.blocks.len > limits.blocks) {
            return error.TooLarge;
        }
        if (source.products.len > limits.products) return error.TooLarge;
        var products = source.products;
        for (0..products.len) |i| try validProduct(products.take(), i);
        if (source.operations != 0 and source.replies.len != 0) return error.InvalidImports;
        const import_count = @max(source.operations, source.replies.len);
        if (import_count > limits.imports) return error.TooLarge;
        if (source.entry >= source.blocks.len) return error.InvalidEntry;
        var signatures = source.signatures;
        for (0..signatures.len) |_| {
            const sig = signatures.take();
            try valid(source, sig.input);
            try valid(source, sig.output);
        }
        var count: usize = 0;
        var remaining = limits.operations;
        var blocks = source.blocks;
        for (0..blocks.len) |_| {
            const b = blocks.take();
            if (b.signature >= source.signatures.len) return error.InvalidSignature;
            if (b.capture) |sort| try valid(source, sort);
            if (b.body.len > remaining) return error.TooLarge;
            if (literal_profile) try catalog.checkLocalSlots(b.first(), b.body.len);
            remaining -= b.body.len;
            count += b.body.len;
            if (literal_profile and count > max_reservation / @sizeOf(d.Op)) {
                return error.OutOfMemory;
            }
            var body = b.body;
            for (0..body.len) |_| {
                const op = body.take();
                if (op != .handle) continue;
                const range = op.handle.successors orelse continue;
                if (range.count > remaining) return error.TooLarge;
                remaining -= range.count;
            }
            _ = std.math.add(usize, b.first(), b.body.len) catch return error.TooLarge;
        }
        const root = source.blocks.at(source.entry);
        const sig = source.signatures.at(root.signature);
        if (root.capture != null or (sig.input != .bit and sig.input != .names) or
            sig.output != .bit)
        {
            return error.InvalidEntry;
        }
        if (sig.performs) return error.UndeclaredEffect;
        try checkBlocks(source);
        return .{ .ops = count, .replies = import_count };
    }

    fn init(
        alloc: Allocator,
        source: d.Program,
        limits: Limits,
        comptime mode: enum { plain, bound, issued },
        options: switch (mode) {
            .plain => void,
            .bound => Contract,
            .issued => struct { contract: Contract, max_bytes: usize },
        },
    ) !*const CheckedProgram {
        const input = decode.Program.from(source);
        const layout = try validate(input, limits, mode != .plain);
        const overhead = if (mode == .bound) @sizeOf(Storage) else 0;
        if (mode != .plain and layout.replies > max_reservation - overhead) {
            return error.OutOfMemory;
        }
        // Binding alone reserves the expanded count before hashing. When issuing,
        // the image already reserves space for every import.
        const stored = if (mode == .bound) layout.replies else source.replies.len;
        const image_len = if (mode == .issued)
            try literal.runtimeSize(source, options.contract, options.max_bytes)
        else
            0;
        const contract = switch (mode) {
            .plain => {},
            .bound => options,
            .issued => options.contract,
        };
        if (mode != .plain) _ = try literal.sourceSize(source, contract);
        const buffer = try Storage.create(alloc, input, layout, stored, image_len);
        errdefer alloc.free(buffer.owner.memory);
        if (mode != .plain) {
            const id = try literal.bind(source, contract);
            const image = buffer.image;
            buffer.owner.evidence = if (mode == .bound)
                .{ .bound = id }
            else
                .{ .issued = try literal.emit(image, source, id, contract) };
        }
        return @ptrCast(buffer.owner);
    }

    fn checkBlocks(source: decode.Program) !void {
        var blocks = source.blocks;
        for (0..blocks.len) |_| {
            const b = blocks.take();
            const sig = source.signatures.at(b.signature);
            var slots = Slots.init(source, b, sig.input, null);
            var body = b.body;
            for (0..body.len) |_| {
                const op = body.take();
                slots.append(try infer(source, &slots, op, sig));
            }
            if (slots.distant_kind != null) try checkOffers(source, &slots, sig);
            try require(&slots, b.result, sig.output);
            if (b.branch) |edge| {
                try require(&slots, edge.when, .bit);
                if (edge.target >= source.blocks.len) return error.InvalidTarget;
                const target = source.blocks.at(edge.target);
                if (!std.meta.eql(target.capture, b.capture)) return error.InvalidCapture;
                const next = source.signatures.at(target.signature);
                try effects(sig, next);
                if (!std.meta.eql(next.input, sig.output) or
                    !std.meta.eql(next.output, sig.output))
                {
                    return error.WrongSort;
                }
            }
        }
    }
};

fn valid(source: decode.Program, sort: Sort) !void {
    switch (sort) {
        .record => |i| if (i >= source.products.len) return error.InvalidProduct,
        .function, .binding => |i| if (i >= source.signatures.len) return error.InvalidSignature,
        .unit, .bit, .byte, .cell, .byte_cell, .name, .names, .natural, .natural_cell => {},
    }
}

fn validProduct(fields: d.Product, index: usize) !void {
    for ([_]Sort{ fields.left, fields.right }) |field| {
        switch (field) {
            .unit, .bit, .byte, .name, .names, .natural => {},
            .record => |i| if (i >= index) return error.InvalidProduct,
            .function, .binding, .cell, .byte_cell, .natural_cell => return error.InvalidProduct,
        }
    }
}

fn contents(location: Sort) !Sort {
    return switch (location) {
        .cell => .bit,
        .byte_cell => .byte,
        .natural_cell => .natural,
        .binding => |i| .{ .function = i },
        else => error.WrongSort,
    };
}

const Projections = struct {
    outer: usize = 0,
    depth: usize = 0,
    path: u64 = 0,

    fn push(self: *Projections, i: usize, right: bool) void {
        if (self.depth == 0) self.outer = i;
        self.depth += 1;
        self.path = (self.path << 1) | @intFromBool(right);
    }

    fn prefix(self: Projections, slots: *const Slots, count: usize) !u64 {
        var i = self.outer;
        var steps: Projections = .{};
        while (steps.depth < count) {
            switch (slots.block.body.at(i - slots.block.first())) {
                .copy => |s| i = s,
                .project => |p| {
                    steps.push(i, p.right);
                    i = p.value;
                },
                else => unreachable,
            }
        }
        return steps.path;
    }

    fn apply(self: Projections, slots: *const Slots, input: Sort) !Sort {
        var value = input;
        var remaining = self.depth;
        var path = self.path;
        while (remaining > 0) {
            const count = @min(remaining, @bitSizeOf(@TypeOf(path)));
            for (0..count) |_| {
                value = try project(slots.program, value, path & 1 != 0);
                path >>= 1;
            }
            remaining -= count;
            if (remaining > 0) path = try self.prefix(slots, remaining);
        }
        return value;
    }
};

const Slots = struct {
    program: decode.Program,
    block: decode.Block,
    len: usize = 0,
    output: ?[]Sort,
    distant_kind: ?d.ReplyKind = null,
    mixed: bool = false,
    older_ready: bool = false,
    walk_left: usize = std.math.maxInt(usize),
    recent: [192]Sort = undefined,
    older: [64]?struct { slot: usize, sort: Sort } = undefined,

    fn init(source: decode.Program, block: decode.Block, input: Sort, dest: ?[]Sort) Slots {
        var slots: Slots = .{ .program = source, .block = block, .output = dest };
        slots.append(input);
        if (block.capture) |sort| slots.append(sort);
        return slots;
    }

    fn distant(self: *const Slots, position: usize, first: usize, count: usize) bool {
        return count > 1 and position - first > self.recent.len;
    }

    fn append(self: *Slots, sort: Sort) void {
        if (self.output) |out| out[self.len] = sort;
        self.recent[self.len % self.recent.len] = sort;
        self.len += 1;
    }

    fn cached(self: *const Slots, i: usize) ?Sort {
        if (self.output) |out| return out[i];
        if (self.len - i <= self.recent.len) return self.recent[i % self.recent.len];
        if (!self.older_ready) return null;
        const hit = self.older[i % self.older.len] orelse return null;
        return if (hit.slot == i) hit.sort else null;
    }

    fn earlier(self: *Slots, slot: usize) !Sort {
        var i = slot;
        var calls: usize = 0;
        var location: ?bool = null;
        var projections: Projections = .{};
        var sort: Sort = while (i != 0) {
            self.walk_left -|= 1;
            if (self.cached(i)) |known| break known;
            if (i == 1 and self.block.capture != null) break self.block.capture.?;
            const op = self.block.body.at(i - self.block.first());
            switch (op) {
                .literal, .negate, .both, .xor_bits, .bit_at, .same_name => break .bit,
                .byte, .add_bytes => break .byte,
                .zero, .prepend, .increment, .pred0 => break .natural,
                .is_zero, .odd => break .bit,
                .perform => {
                    const sig = self.program.signatures.at(self.block.signature);
                    break replySort(sig.perform_result);
                },
                .request => |r| {
                    const kind = try declaredReply(self.program, r.site);
                    break replySort(kind);
                },
                .write, .observe, .require_true => break .unit,
                .pick_name => break .name,
                .pair => |pair| break .{ .record = pair.product },
                .project => |p| {
                    projections.push(i, p.right);
                    i = p.value;
                },
                .interpret => |h| {
                    calls += 1;
                    i = h.on_return;
                },
                .close => |c| {
                    const target = self.program.blocks.at(c.block);
                    break .{ .function = target.signature };
                },
                .copy => |src| i = src,
                .fresh, .read => |src| {
                    if (calls == 0 and location == null) {
                        location = op == .fresh;
                    }
                    i = src;
                },
                .handle => |h| {
                    calls += 1;
                    i = h.on_return orelse h.body;
                },
                .call => |pair| {
                    calls += 1;
                    i = pair[0];
                },
            }
        } else self.program.signatures.at(self.block.signature).input;
        while (calls != 0) : (calls -= 1) {
            const sig = switch (sort) {
                .binding, .function => |sig| sig,
                else => unreachable,
            };
            sort = self.program.signatures.at(sig).output;
        }
        sort = try projections.apply(self, sort);
        const cell = location orelse return sort;
        return indirect(sort, cell);
    }

    fn indirect(sort: Sort, cell: bool) Sort {
        return switch (sort) {
            .bit, .cell => if (cell) .cell else .bit,
            .byte, .byte_cell => if (cell) .byte_cell else .byte,
            .natural, .natural_cell => if (cell) .natural_cell else .natural,
            .function, .binding => |sig| if (cell) .{ .binding = sig } else .{ .function = sig },
            .unit, .name, .names, .record => unreachable,
        };
    }
};

fn at(slots: *Slots, i: usize) !Sort {
    if (i >= slots.len) return error.InvalidSlot;
    if (slots.cached(i)) |known| return known;
    const sort = try slots.earlier(i);
    if (!slots.older_ready) {
        @memset(&slots.older, null);
        slots.older_ready = true;
    }
    slots.older[i % slots.older.len] = .{ .slot = i, .sort = sort };
    return sort;
}

fn require(slots: *Slots, i: usize, sort: Sort) !void {
    if (!std.meta.eql(try at(slots, i), sort)) return error.WrongSort;
}

fn unary(slots: *Slots, i: usize, input: Sort, output: Sort) !Sort {
    try require(slots, i, input);
    return output;
}

fn effects(caller: d.Signature, callee: d.Signature) !void {
    if (callee.requests and !caller.requests) return error.UndeclaredEffect;
    if (callee.performs and !caller.performs) return error.UndeclaredEffect;
    if (callee.performs and caller.perform_result != callee.perform_result) return error.WrongSort;
}

fn callable(
    source: decode.Program,
    slots: *Slots,
    index: usize,
    caller: d.Signature,
) !d.Signature {
    const value = try at(slots, index);
    if (value != .function) return error.WrongSort;
    const signature = source.signatures.at(value.function);
    try effects(caller, signature);
    return signature;
}

fn replySort(kind: d.ReplyKind) Sort {
    return switch (kind) {
        .bit => .bit,
        .byte => .byte,
        .names => .names,
    };
}

fn replyKindOf(
    source: decode.Program,
    slots: *Slots,
    index: usize,
    caller: d.Signature,
) !d.ReplyKind {
    return replyKind(try callable(source, slots, index, caller));
}

fn replyKind(clause: d.Signature) !d.ReplyKind {
    if (clause.input != .bit) return error.WrongSort;
    return switch (clause.output) {
        .bit => .bit,
        .byte => .byte,
        .names => .names,
        else => error.WrongSort,
    };
}

fn declaredReply(source: decode.Program, site: usize) !d.ReplyKind {
    if (site < source.operations) return .bit;
    if (site >= source.replies.len) return error.InvalidSite;
    return source.replies.at(site);
}

fn infer(source: decode.Program, slots: *Slots, op: d.Op, caller: d.Signature) !Sort {
    switch (op) {
        .literal => return .bit,
        .byte => return .byte,
        .zero => return .natural,
        .prepend => |p| return unary(slots, p.high, .natural, .natural),
        .increment, .pred0 => |i| return unary(slots, i, .natural, .natural),
        .is_zero, .odd => |i| return unary(slots, i, .natural, .bit),
        .add_bytes => |pair| {
            for ([_]usize{ pair[0], pair[1] }) |i| try require(slots, i, .byte);
            return .byte;
        },
        .bit_at => |bit| return unary(slots, bit.value, .byte, .bit),
        .copy => |i| return at(slots, i),
        .negate => |i| return unary(slots, i, .bit, .bit),
        .both, .xor_bits => |pair| {
            for ([_]usize{ pair[0], pair[1] }) |i| try require(slots, i, .bit);
            return .bit;
        },
        .fresh => |i| return switch (try at(slots, i)) {
            .bit => .cell,
            .byte => .byte_cell,
            .natural => .natural_cell,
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
            const target = source.blocks.at(closure.block);
            if (target.capture) |sort| {
                try require(slots, closure.capture orelse return error.InvalidCapture, sort);
            } else if (closure.capture != null) return error.InvalidCapture;
            return .{ .function = target.signature };
        },
        .call => |pair| {
            const signature = try callable(source, slots, pair[0], caller);
            try require(slots, pair[1], signature.input);
            return signature.output;
        },
        .handle => |h| return handle(source, slots, h, caller),
        .interpret => |h| return interpret(source, slots, h, caller),
        .same_name, .pick_name, .pair, .project, .observe, .require_true => {
            return inferRecord(source, slots, op);
        },
        .perform => |i| {
            if (!caller.performs) return error.UndeclaredEffect;
            try require(slots, i, .bit);
            return replySort(caller.perform_result);
        },
        .request => |r| return requestResult(source, slots, r, caller),
    }
}

fn project(source: decode.Program, value: Sort, right: bool) !Sort {
    if (value == .names) return .name;
    if (value != .record) return error.WrongSort;
    const fields = source.products.at(value.record);
    return if (right) fields.right else fields.left;
}

fn inferRecord(source: decode.Program, slots: *Slots, op: d.Op) !Sort {
    switch (op) {
        .same_name => |pair| {
            try require(slots, pair[0], .name);
            try require(slots, pair[1], .name);
            return .bit;
        },
        .pick_name => |pick| {
            try require(slots, pick.condition, .bit);
            try require(slots, pick.yes, .name);
            try require(slots, pick.no, .name);
            return .name;
        },
        .pair => |pair| {
            if (pair.product >= source.products.len) return error.InvalidProduct;
            const fields = source.products.at(pair.product);
            try require(slots, pair.left, fields.left);
            try require(slots, pair.right, fields.right);
            return .{ .record = pair.product };
        },
        .project => |p| return project(source, try at(slots, p.value), p.right),
        .observe => |i| {
            if (try at(slots, i) != .record) return error.WrongSort;
            return .unit;
        },
        .require_true => |i| {
            try require(slots, i, .bit);
            return .unit;
        },
        else => unreachable,
    }
}

fn interpret(
    source: decode.Program,
    slots: *Slots,
    h: @FieldType(d.Op, "interpret"),
    caller: d.Signature,
) !Sort {
    const body = try handle(source, slots, .{
        .body = h.body,
        .argument = h.argument,
        .clause = h.clause,
        .allow_shallow = true,
        .successors = .{ .first = h.successor, .count = 1 },
    }, caller);
    const deep = try callable(source, slots, h.on_return, caller);
    if (!std.meta.eql(body, deep.input)) return error.WrongSort;
    for ([_]usize{ h.on_bare, h.on_successor }) |index| {
        const path = try callable(source, slots, index, caller);
        if (!std.meta.eql(path.input, body)) return error.WrongSort;
        if (!std.meta.eql(path.output, deep.output)) return error.WrongSort;
    }
    return deep.output;
}

fn handle(
    source: decode.Program,
    slots: *Slots,
    h: @FieldType(d.Op, "handle"),
    caller: d.Signature,
) !Sort {
    const kind = try replyKindOf(source, slots, h.clause, caller);
    if (h.successors) |range| {
        if (range.first > slots.len or range.count > slots.len - range.first) {
            return error.InvalidSlot;
        }
        if (slots.distant(slots.len, range.first, range.count)) {
            if (slots.distant_kind) |prior| slots.mixed = slots.mixed or prior != kind;
            slots.distant_kind = kind;
        } else {
            for (0..range.count) |i| {
                if (try replyKindOf(source, slots, range.first + i, caller) != kind) {
                    return error.WrongSort;
                }
            }
        }
    }
    var inside = caller;
    inside.performs = true;
    inside.perform_result = kind;
    const body = try callable(source, slots, h.body, inside);
    try require(slots, h.argument, body.input);
    if (h.allow_shallow) try effects(caller, body);
    if (h.on_return) |slot| {
        const finish = try callable(source, slots, slot, caller);
        if (!std.meta.eql(finish.input, body.output)) return error.WrongSort;
        if (h.allow_shallow and !std.meta.eql(finish.output, body.output)) {
            return error.WrongSort;
        }
        return finish.output;
    }
    return body.output;
}

fn requestResult(
    source: decode.Program,
    slots: *Slots,
    r: @FieldType(d.Op, "request"),
    caller: d.Signature,
) !Sort {
    if (!caller.requests) return error.UndeclaredEffect;
    const reply = try declaredReply(source, r.site);
    try require(slots, r.payload, .bit);
    if (!r.repeatable and r.successor_target == .performer) return error.OneShot;
    if (r.nested) |index| {
        if (r.repeatable or r.computation != null) return error.InvalidNested;
        if (index >= source.blocks.len) return error.InvalidTarget;
        const child = source.blocks.at(index);
        if (child.capture != null) return error.InvalidCapture;
        const sig = source.signatures.at(child.signature);
        if (sig.performs) return error.UndeclaredEffect;
        if (sig.input != .bit or sig.output != .bit or reply != .bit) {
            return error.WrongSort;
        }
    }
    if (r.computation) |slot| {
        const computation = try callable(source, slots, slot, caller);
        if (try replyKind(computation) != reply) return error.WrongSort;
        if (r.successor_target == .performer and computation.performs) {
            if (!std.meta.eql(caller.output, replySort(computation.perform_result))) {
                return error.WrongSort;
            }
        }
    }
    return replySort(reply);
}

const Prefix = struct { end: usize = 0, kind: ?d.ReplyKind = null };

// Count logical slot visits here. Wire lookups can themselves require scans.
fn checkOffers(source: decode.Program, slots: *Slots, caller: d.Signature) !void {
    var prefix: Prefix = .{};
    const replay_cost = std.math.maxInt(usize) - slots.walk_left;
    var owners = Slots.init(source, slots.block, caller.input, null);
    slots.walk_left = slots.len;
    var body = slots.block.body;
    for (0..body.len) |offset| {
        const op = body.take();
        const position = slots.block.first() + offset;
        if (slots.mixed) owners.append(try infer(source, &owners, op, caller));
        if (op != .handle) continue;
        const range = op.handle.successors orelse continue;
        if (!slots.distant(position, range.first, range.count)) continue;
        const end = range.first + range.count;
        if (prefix.end >= end) continue;
        const kind = if (slots.mixed) owners.distant_kind.? else slots.distant_kind.?;
        var i = @max(prefix.end, range.first);
        while (i < end) {
            if (slots.walk_left == 0) {
                prefix = try checkNext(source, slots, caller, prefix, replay_cost);
                slots.walk_left = slots.len;
                i = @max(i, prefix.end);
                continue;
            }
            if (try replyKindOf(source, slots, i, caller) != kind) return error.WrongSort;
            i += 1;
        }
    }
}

// Every offered slot below cursor is valid under this block's signature.
// The caller has an uncovered slot, so at least one list extends past it.
fn checkNext(
    source: decode.Program,
    slots: *Slots,
    caller: d.Signature,
    prefix: Prefix,
    replay_cost: usize,
) !Prefix {
    const cursor = prefix.end;
    var first = slots.len;
    var end = cursor;
    var body = slots.block.body;
    for (0..body.len) |offset| {
        const op = body.take();
        const position = slots.block.first() + offset;
        if (op != .handle) continue;
        const range = op.handle.successors orelse continue;
        if (!slots.distant(position, range.first, range.count)) continue;
        const limit = range.first + range.count; // bounds checked at the handle
        if (limit <= cursor or range.first > first) continue;
        if (range.first == first and limit <= end) continue;
        first = range.first;
        end = limit;
    }
    std.debug.assert(end > cursor and end <= slots.len);
    const start = @max(first, cursor);
    const kind = try replyKindOf(source, slots, start, caller);
    if (first < cursor and kind != prefix.kind) return error.WrongSort;
    if (!slots.mixed and kind != slots.distant_kind.?) return error.WrongSort;
    for (start + 1..end) |i| {
        if (try replyKindOf(source, slots, i, caller) != kind) return error.WrongSort;
    }
    if (slots.mixed) try checkOwners(slots, caller, cursor, end, kind, replay_cost);
    return .{ .end = end, .kind = kind };
}

fn checkOwners(
    slots: *const Slots,
    caller: d.Signature,
    cursor: usize,
    end: usize,
    kind: d.ReplyKind,
    replay_cost: usize,
) !void {
    const source = slots.program;
    for ([_]bool{ false, true }) |replay| {
        var owners = if (replay) Slots.init(source, slots.block, caller.input, null) else slots.*;
        owners.walk_left = replay_cost;
        var body = slots.block.body;
        for (0..body.len) |offset| {
            const op = body.take();
            const position = slots.block.first() + offset;
            if (replay) owners.append(try infer(source, &owners, op, caller));
            if (op != .handle) continue;
            const range = op.handle.successors orelse continue;
            if (range.first < cursor or range.first >= end) continue;
            if (!slots.distant(position, range.first, range.count)) continue;
            if (!replay and owners.walk_left == 0 and replay_cost != std.math.maxInt(usize)) break;
            const expected = if (replay)
                owners.distant_kind.?
            else
                try replyKindOf(source, &owners, op.handle.clause, caller);
            if (expected != kind) return error.WrongSort;
        } else return;
    }
    unreachable;
}
