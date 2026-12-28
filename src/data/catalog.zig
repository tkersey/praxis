pub const version: u16 = 1;
pub const Kind = enum(u16) {
    source = 1,
    component = 2,
    program = 3,
    value = 4,
    guest_cut = 5,
    engine_state = 6,
    request = 7,
    reply = 8,
    view = 9,
    evidence = 10,
    runtime = 11,
    receipt = 12,
    archive = 13,
    transfer = 14,
    question = 15,
    candidate = 16,
    manifest = 17,
    promise = 18,
    port = 19,
    plan = 20,
    decoder = 21,
    simulation = 22,
    separator = 23,
    catalog = 24,
};

pub const finite_profile: u16 = 1;
pub const header = .{ "PRAX", "version:u16", "kind:u16", "body_bytes:u64", "digest:[32]u8" };
pub const runtime_v1 = .{
    "profile:u16",
    "binding:[32]u8",
    "action_count:u16",
    "states:vec(sort:u16,view:u32)",
    "edges:vec(output:u32,target:u32)",
};
pub const guest_cut_v1 = .{
    "profile:u16",
    "binding:[32]u8",
    "runtime_kind:u16",
    "runtime_version:u16",
    "runtime_digest:[32]u8",
    "phase:u16",
    "payload_tag:u16",
    "class:u32",
};

pub const source_v1 = .{
    "profile:u16",
    "form:u16",
    "protocol:u16",
    "visible:u8",
    "ops:vec(op:u16)",
};
pub const SourceForm = enum(u16) { boolean = 1 };
pub const Protocol = enum(u16) { inspect = 1, activate = 2, remove = 3, amend = 4 };
pub const BooleanOp = enum(u16) {
    reply = 1,
    zero = 2,
    one = 3,
    first = 4,
    second = 5,
    negate = 6,
    xor_bits = 7,
    both = 8,
    either = 9,
};

pub const Action = union(enum) {
    activate: u2,
    reply: u1,
    stale: u2,
    remove: u2,
    add: u2,

    pub const Role = enum { caller, amendment };

    pub fn role(self: Action) Role {
        return switch (self) {
            .activate, .reply, .stale => .caller,
            .remove, .add => .amendment,
        };
    }

    pub fn code(self: Action) u16 {
        return switch (self) {
            .activate => |y| y,
            .reply => |r| 4 + @as(u16, r),
            .stale => |y| 6 + @as(u16, y),
            .remove => |atom| 10 + @as(u16, atom),
            .add => |atom| 14 + @as(u16, atom),
        };
    }

    pub fn key(self: Action) ?u1 {
        return switch (self) {
            .activate => 0,
            .reply => 1,
            else => null,
        };
    }
};
