pub const Sort = union(enum) { unit, bit, cell, function: usize, binding: usize };
pub const Signature = struct {
    input: Sort,
    output: Sort,
    requests: bool = false,
    performs: bool = false,
};
pub const Slot = usize;
pub const Pair = struct { Slot, Slot };

pub const Op = union(enum) {
    literal: bool,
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
        successors: ?struct { first: Slot, count: usize } = null,
    },
    perform: Slot,
    request: struct {
        site: usize,
        payload: Slot,
        repeatable: bool = false,
        computation: ?Slot = null,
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
    entry: usize = 0,
};
