pub const Sort = union(enum) { unit, bit, byte, cell, byte_cell, function: usize, binding: usize };
pub const ReplyKind = enum { bit, byte };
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
    entry: usize = 0,
};
