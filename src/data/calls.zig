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

pub const Change = enum {
    increment,
    pred0,

    pub const Shift = enum(u2) { increase, decrease, same };

    pub fn shift(self: Change, zero: ?bool) ?Shift {
        return switch (self) {
            .increment => .increase,
            .pred0 => if (zero orelse return null) .same else .decrease,
        };
    }
};

pub const Number = struct {
    input: Slot,
    rule: union(enum) { change: Change, is_zero, odd },

    pub fn testBit(self: Number, zero: ?bool, odd: ?bool) ?bool {
        return switch (self.rule) {
            .is_zero => zero,
            .odd => odd,
            .change => null,
        };
    }
};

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

    pub fn number(self: Op) ?Number {
        return switch (self) {
            .increment => |i| .{ .input = i, .rule = .{ .change = .increment } },
            .pred0 => |i| .{ .input = i, .rule = .{ .change = .pred0 } },
            .is_zero => |i| .{ .input = i, .rule = .is_zero },
            .odd => |i| .{ .input = i, .rule = .odd },
            else => null,
        };
    }

    pub fn local(self: Op, slots: anytype, cells: anytype) ?@TypeOf(slots[0]) {
        return switch (self) {
            .copy => |i| slots[i],
            .read => |i| cells[slots[i].cell],
            .write => |p| blk: {
                cells[slots[p[0]].cell] = slots[p[1]];
                break :blk .unit;
            },
            .literal => |v| .{ .bit = v },
            .negate => |i| .{ .bit = !slots[i].bit },
            .both => |p| .{ .bit = slots[p[0]].bit and slots[p[1]].bit },
            .xor_bits => |p| .{ .bit = slots[p[0]].bit != slots[p[1]].bit },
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
