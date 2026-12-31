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
pub const open_profile: u16 = 2;

// The source-facing API uses host indices. The literal record carries local
// IDs. The declaration order of these operands is their wire order.
pub const SignatureId = enum(u32) { _ };
pub const BlockId = enum(u32) { _ };
pub const ImportId = enum(u32) { _ };
pub const SlotId = enum(u32) { _ };
pub const ProductId = enum(u32) { _ };

pub const CallClose = struct { block: BlockId, capture: ?SlotId };
pub const CallBranch = struct { when: SlotId, target: BlockId };
pub const CallSpan = struct { first: SlotId, count: u32 };
pub const CallHandle = struct {
    body: SlotId,
    argument: SlotId,
    clause: SlotId,
    on_return: ?SlotId,
    allow_shallow: bool,
    successors: ?CallSpan,
};
pub const CallRequest = struct {
    site: ImportId,
    payload: SlotId,
    repeatable: bool,
    computation: ?SlotId,
    nested: ?BlockId,
};
pub const CallPickName = struct { condition: SlotId, yes: SlotId, no: SlotId };
pub const CallPair = struct { product: ProductId, left: SlotId, right: SlotId };
pub const CallProject = struct { value: SlotId, right: bool };
pub const CallInterpret = struct {
    body: SlotId,
    argument: SlotId,
    clause: SlotId,
    on_return: SlotId,
    on_bare: SlotId,
    successor: SlotId,
    on_successor: SlotId,
};
pub const CallPrepend = struct { high: SlotId, low: u32 };

pub const literal_source = .{
    "profile:u16",
    "signatures:vec(Signature)",
    "replies:vec(CallReply)",
    "blocks:vec(Block)",
    "entry:u32",
    "nonempty_products_only:(CallExtension,vec(Product))",
};
pub const CallExtension = enum(u16) { products = 1 };
pub const CallReply = enum(u16) { bit = 1, byte = 2, names = 3 };
pub const CallBody = enum(u16) { literal = 1 };

pub const literal_rules = .{ "profile:u16", "rules:remaining_bytes" };
pub const literal_runtime = .{
    "profile:u16",
    "binding:[32]u8",
    "rules:(kind:u16,version:u16,profile:u16,digest:[32]u8)",
    "nominal_types:vec(Product)",
    "interfaces:vec(Signature)",
    "imports:vec(CallReply)",
    "constants:empty_vec",
    "blocks:vec(Block)",
    "handlers:empty_vec",
    "variants:vec(CallBody)",
    "entries:vec(block:u32)",
    "exits:empty_vec",
    "support:vec(u8)",
    "roots:vec(block:u32)",
};

/// The final slot must fit even when the exclusive end would overflow.
pub fn checkLocalSlots(first: usize, count: usize) error{IndexTooLarge}!void {
    const last = @import("std").math.maxInt(u32);
    if (first > last or (count != 0 and count - 1 > last - first))
        return error.IndexTooLarge;
}

// The source and runtime share these fields. Vectors begin with a u64 length.
// An option has a 0 or 1 byte before its possible payload. A successor span
// refers to local slots and carries no inline elements. Both fields are u32.
pub const literal_signature = .{
    "input:CallSort",
    "output:CallSort",
    "requests:bool",
    "performs:bool",
    "perform_result:CallReply",
};
pub const literal_block = .{
    "signature:u32",
    "capture:?CallSort",
    "body:vec(CallOp)",
    "result:u32",
    "branch:?(when:u32,target:u32)",
};
// Each u16 tag precedes its payload. Function values and their cells name a signature.
pub const literal_calls = .{
    "function:(signature:u32)",
    "binding:(signature:u32)",
    "literal:(bit:bool)",
    "byte:(value:u8)",
    "add_bytes:(left:u32,right:u32)",
    "bit_at:(value:u32,index:u8)",
    "copy:(value:u32)",
    "negate:(value:u32)",
    "both:(left:u32,right:u32)",
    "xor_bits:(left:u32,right:u32)",
    "fresh:(value:u32)",
    "read:(cell:u32)",
    "write:(cell:u32,value:u32)",
    "close:(block:u32,capture:?u32)",
    "call:(function:u32,argument:u32)",
    "handle:(body:u32,argument:u32,clause:u32,on_return:?u32,allow_shallow:bool," ++
        "successors:?(first:u32,count:u32))",
    "perform:(payload:u32)",
    "request:(site:u32,payload:u32,repeatable:bool,computation:?u32,nested:?u32)",
    "request_performer:(site:u32,payload:u32,repeatable:true,computation:?u32,nested:?u32)",
};
pub const CallSort = enum(u16) {
    unit = 1,
    bit = 2,
    byte = 3,
    cell = 4,
    byte_cell = 5,
    function = 6,
    binding = 7,
    name = 8,
    names = 9,
    record = 10,
    natural = 11,
    natural_cell = 12,
};
pub const CallOp = enum(u16) {
    literal = 1,
    byte = 2,
    add_bytes = 3,
    bit_at = 4,
    copy = 5,
    negate = 6,
    both = 7,
    xor_bits = 8,
    fresh = 9,
    read = 10,
    write = 11,
    close = 12,
    call = 13,
    handle = 14,
    perform = 15,
    request = 16,
    request_performer = 17,
    same_name = 18,
    pick_name = 19,
    pair = 20,
    project = 21,
    observe = 22,
    require_true = 23,
    interpret = 24,
    zero = 25,
    prepend = 26,
    increment = 27,
    pred0 = 28,
    is_zero = 29,
    odd = 30,
};

pub const literal_product = .{ "left:CallSort", "right:CallSort" };
pub const literal_records = .{
    "record:(product:u32)",
    "same_name:(left:u32,right:u32)",
    "pick_name:(condition:u32,yes:u32,no:u32)",
    "pair:(product:u32,left:u32,right:u32)",
    "project:(value:u32,right:bool)",
    "observe:(record:u32)",
    "require_true:(condition:u32)",
    "interpret:(body:u32,argument:u32,clause:u32,on_return:u32,on_bare:u32," ++
        "successor:u32,on_successor:u32)",
};
pub const literal_naturals = .{
    "zero:()",
    "prepend:(high:u32,low:u32)",
    "increment:(value:u32)",
    "pred0:(value:u32)",
    "is_zero:(value:u32)",
    "odd:(value:u32)",
};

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

pub const TrialPhase = enum(u16) { captured = 1 };
pub const TrialNode = enum(u16) {
    continuation = 1,
    closure = 2,
    cell = 3,
    name = 4,
    names = 5,
    record = 6,
    natural = 7,
};
pub const TrialDispatch = enum(u16) { plain = 1, handle = 2, perform = 3, interpret = 4 };
pub const TrialRoute = enum(u16) { deep = 1, bare = 2, successor = 3 };
pub const TrialValue = enum(u16) {
    unit = 1,
    bit = 2,
    byte = 3,
    cell = 4,
    function = 5,
    name = 6,
    names = 7,
    record = 8,
    natural = 9,
};
pub const TrialAccess = enum(u16) { local = 1 };
pub const trial_cut = .{
    "profile:u16",
    "binding:[32]u8",
    "runtime:(kind:u16,version:u16,profile:u16,digest:[32]u8)",
    "entry:u32",
    "phase:TrialPhase",
    "body:CallBody",
    "contract_version:u16",
    "public_budget:empty_vec",
    "imports:vec([16]u8)",
    "root:(TrialNode,index:u32)",
    "nodes:vec(kind:TrialNode,type:u32,payload)",
    "pending:(site:u32,payload:bool)",
    "evidence:empty_vec",
    "duties:empty_vec",
    "semantic_work:empty_vec",
};
pub const trial_continuation = .{
    "installations:u64",
    "frames:vec(block:u32,pc:u32,dispatch:TrialDispatch,slots:vec(TrialValue))",
    "dispatch:plain=(owner:?u32)",
    "dispatch:handle=(owner:?u32,clause:u32,id:u64)",
    "dispatch:perform=(live:bool,original_owner:u32,entered_clause:?u32)",
    "dispatch:interpret=(owner:?u32,clause:u32,id:u64,route:TrialRoute,converting:bool)",
};
pub const trial_closure = .{ "block:u32", "capture:?TrialValue" };
pub const trial_cell = .{ "access:TrialAccess", "contents:TrialValue" };
pub const trial_atom = .{"name:u64"};
pub const trial_names = .{ "x:u64", "y:u64" };
pub const trial_record = .{ "left:TrialValue", "right:TrialValue" };
pub const trial_natural = .{"limbs:vec(u32)"};

pub const EngineDelta = enum(u16) { replay = 1 };
pub const EngineCommand = enum(u16) { bit_reply = 1 };
pub const bit_engine = [2]u8{ 2, 0 } ++ "Praxis/Open/1/literal-bit-reply/observed/1".*;
pub const engine_cursor = .{
    "profile:u16",
    "binding:[32]u8",
    "runtime:(kind:u16,version:u16,profile:u16,digest:[32]u8)",
    "engine:(kind:u16,version:u16,profile:u16,digest:[32]u8)",
    "committed_cut:vec(u8)",
    "command:EngineCommand",
    "identity:u64",
    "reply:bool",
    "frames:u64,values:u64,closures:u64,cells:u64,records:u64,limbs:u64",
    "initial_epoch:u64",
    "delta:EngineDelta",
    "private_steps:u64",
    "epoch:u64",
    "uncommitted_outputs:empty_vec",
};
