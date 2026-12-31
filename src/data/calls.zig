pub const Sort = union(enum) {
    unit,
    bit,
    byte,
    cell,
    byte_cell,
    function: usize,
    binding: usize,
    name,
    names,
    record: usize,
    natural,
    natural_cell,
};
pub const Product = struct { left: Sort, right: Sort };
pub const ReplyKind = enum { bit, byte, names };
pub const Signature = struct {
    input: Sort,
    output: Sort,
    requests: bool = false,
    performs: bool = false,
    perform_result: ReplyKind = .bit,
};
pub const Slot = usize;
pub const Pair = struct { Slot, Slot };

pub const Op = union(enum) {
    literal: bool,
    byte: u8,
    add_bytes: Pair,
    bit_at: struct { value: Slot, index: u3 },
    copy: Slot,
    negate: Slot,
    both: Pair,
    xor_bits: Pair,
    fresh: Slot,
    read: Slot,
    write: Pair,
    close: struct { block: usize, capture: ?Slot = null },
    call: Pair,
    handle: struct {
        body: Slot,
        argument: Slot,
        clause: Slot,
        on_return: ?Slot = null,
        allow_shallow: bool = false,
        successors: ?struct { first: Slot, count: usize } = null,
    },
    perform: Slot,
    request: struct {
        site: usize,
        payload: Slot,
        repeatable: bool = false,
        successor_target: enum { ambient, performer } = .ambient,
        computation: ?Slot = null,
        nested: ?usize = null,
    },
    same_name: Pair,
    pick_name: struct { condition: Slot, yes: Slot, no: Slot },
    pair: struct { product: usize, left: Slot, right: Slot },
    project: struct { value: Slot, right: bool },
    observe: Slot,
    require_true: Slot,
    interpret: struct {
        body: Slot,
        argument: Slot,
        clause: Slot,
        on_return: Slot,
        on_bare: Slot,
        successor: Slot,
        on_successor: Slot,
    },
    zero,
    prepend: struct { high: Slot, low: u32 },
    increment: Slot,
    pred0: Slot,
    is_zero: Slot,
    odd: Slot,

    pub fn guard(self: Op, slots: anytype) ?bool {
        return switch (self) {
            .literal => |v| v,
            .negate => |i| !slots[i].bit,
            .both => |p| slots[p[0]].bit and slots[p[1]].bit,
            .xor_bits => |p| slots[p[0]].bit != slots[p[1]].bit,
            else => null,
        };
    }
};

pub const Block = struct {
    signature: usize,
    capture: ?Sort = null,
    body: []const Op,
    result: Slot,
    branch: ?struct { when: Slot, target: usize } = null,

    pub fn first(self: Block) usize {
        return if (self.capture == null) 1 else 2;
    }
};

pub const Program = struct {
    signatures: []const Signature,
    blocks: []const Block,
    operations: usize = 0,
    replies: []const ReplyKind = &.{},
    products: []const Product = &.{},
    entry: usize = 0,
};
