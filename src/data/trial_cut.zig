//! Inert profile-2 guest_cut wire codec. All reader slices borrow the input.
//! Keep the input stable while reading and discard a cursor after a read error.
//! This layer checks wire syntax and bounds only; semantic admission resolves
//! program references, sorts, graph reachability, and frame links.
const std = @import("std");
const catalog = @import("catalog.zig");
const envelope = @import("envelope.zig");
const literal = @import("literal.zig");
const IoWriter = std.Io.Writer;

pub const contract_version: u16 = 1;
pub const header_size = envelope.header_size;
pub const import_name_bytes: usize = 16;

pub const Table = struct { len: usize, reader: Reader };

pub const Dispatch = union(catalog.TrialDispatch) {
    plain: struct { owner: ?u32 },
    handle: struct { owner: ?u32, clause: catalog.SlotId, attachment: u64 },
    perform: struct { live: bool, owner: u32, entered: ?catalog.SlotId },
    interpret: struct {
        owner: ?u32,
        clause: catalog.SlotId,
        attachment: u64,
        route: catalog.TrialRoute,
        converting: bool,
    },
};

pub const FrameHeader = struct {
    code: catalog.BlockId,
    pc: u32,
    dispatch: Dispatch,
    slot_count: usize,
};

pub const WireValue = union(catalog.TrialValue) {
    unit,
    bit: bool,
    byte: u8,
    cell: u32,
    function: u32,
    name: u32,
    names: u32,
    record: u32,
    natural: u32,
};

pub const NodeHeader = struct {
    kind: catalog.TrialNode,
    type_index: u32,
};

pub const ClosureHeader = struct {
    block: catalog.BlockId,
    has_capture: bool,
};

pub const Header = struct {
    digest: [32]u8,
    binding: [32]u8,
    runtime_digest: [32]u8,
    rest: []const u8,
};

pub const Limits = struct {
    max_bytes: usize = 64 << 20,
    max_imports: usize = 1 << 20,
    max_frames: usize = 64,
    max_nodes: usize = 576,
    max_values: usize = 1024,
    max_limbs: usize = 0,
};

pub const Parsed = struct {
    entry: catalog.BlockId,
    entry_signature: catalog.SignatureId,
    installations: u64,
    imports: []const u8,
    import_count: usize,
    frames: Table,
    nodes: Table,
    closures: usize,
    cells: usize,
    records: usize,
    limbs: usize,
    pending_site: catalog.ImportId,
    pending_payload: bool,
};

pub const Writer = struct {
    out: *IoWriter,

    pub fn index(self: Writer, n: usize) !void {
        const raw = std.math.cast(u32, n) orelse return error.TooLarge;
        try self.out.writeInt(u32, raw, .little);
    }

    pub fn tag(self: Writer, comptime T: type, kind: T) !void {
        try self.out.writeInt(u16, @backingInt(kind), .little);
    }

    pub fn node(self: Writer, kind: catalog.TrialNode, type_index: usize) !void {
        try self.tag(catalog.TrialNode, kind);
        try self.index(type_index);
    }

    pub fn prefix(
        self: Writer,
        binding: [32]u8,
        runtime_digest: [32]u8,
        entry: usize,
        imports: []const [import_name_bytes]u8,
        node_count: usize,
        entry_signature: usize,
        installations: u64,
        frame_count: usize,
    ) !void {
        std.debug.assert(node_count >= 1 and frame_count >= 1);
        try self.out.writeInt(u16, catalog.open_profile, .little);
        try self.out.writeAll(&binding);
        try self.tag(catalog.Kind, .runtime);
        try self.out.writeInt(u16, catalog.version, .little);
        try self.out.writeInt(u16, catalog.open_profile, .little);
        try self.out.writeAll(&runtime_digest);
        try self.index(entry);
        try self.tag(catalog.TrialPhase, .captured);
        try self.tag(catalog.CallBody, .literal);
        try self.out.writeInt(u16, contract_version, .little);
        try self.out.writeInt(u64, 0, .little);
        try self.out.writeInt(u64, imports.len, .little);
        for (imports) |name| try self.out.writeAll(&name);
        try self.node(.continuation, 0);
        try self.out.writeInt(u64, node_count, .little);
        try self.node(.continuation, entry_signature);
        try self.out.writeInt(u64, installations, .little);
        try self.out.writeInt(u64, frame_count, .little);
    }

    pub fn frameHeader(
        self: Writer,
        code: usize,
        pc: usize,
        dispatch: Dispatch,
        slot_count: usize,
    ) !void {
        try self.index(code);
        try self.index(pc);
        try self.tag(catalog.TrialDispatch, std.meta.activeTag(dispatch));
        switch (dispatch) {
            .plain => |p| {
                try self.out.writeByte(@intFromBool(p.owner != null));
                if (p.owner) |owner| try self.out.writeInt(u32, owner, .little);
            },
            .handle => |h| {
                try self.out.writeByte(@intFromBool(h.owner != null));
                if (h.owner) |owner| try self.out.writeInt(u32, owner, .little);
                try self.out.writeInt(u32, @backingInt(h.clause), .little);
                try self.out.writeInt(u64, h.attachment, .little);
            },
            .perform => |p| {
                try self.out.writeByte(@intFromBool(p.live));
                try self.out.writeInt(u32, p.owner, .little);
                try self.out.writeByte(@intFromBool(p.entered != null));
                if (p.entered) |slot| try self.out.writeInt(u32, @backingInt(slot), .little);
            },
            .interpret => |h| {
                try self.out.writeByte(@intFromBool(h.owner != null));
                if (h.owner) |owner| try self.out.writeInt(u32, owner, .little);
                try self.out.writeInt(u32, @backingInt(h.clause), .little);
                try self.out.writeInt(u64, h.attachment, .little);
                try self.tag(catalog.TrialRoute, h.route);
                try self.out.writeByte(@intFromBool(h.converting));
            },
        }
        try self.out.writeInt(u64, slot_count, .little);
    }

    pub fn value(self: Writer, item: WireValue) !void {
        try self.tag(catalog.TrialValue, std.meta.activeTag(item));
        switch (item) {
            .unit => {},
            .bit => |b| try self.out.writeByte(@intFromBool(b)),
            .byte => |b| try self.out.writeByte(b),
            .cell, .function, .name, .names, .record, .natural => |id| {
                try self.out.writeInt(u32, id, .little);
            },
        }
    }

    pub fn closureHeader(self: Writer, sig: usize, block: usize, has_capture: bool) !void {
        try self.node(.closure, sig);
        try self.index(block);
        try self.out.writeByte(@intFromBool(has_capture));
    }

    pub fn cellHeader(self: Writer, sort: catalog.CallSort) !void {
        try self.node(.cell, @backingInt(sort));
        try self.tag(catalog.TrialAccess, .local);
    }

    pub fn nameNode(self: Writer, atom: u64) !void {
        try self.node(.name, @backingInt(catalog.CallSort.name));
        try self.out.writeInt(u64, atom, .little);
    }

    pub fn namesNode(self: Writer, x: u64, y: u64) !void {
        try self.node(.names, @backingInt(catalog.CallSort.names));
        try self.out.writeInt(u64, x, .little);
        try self.out.writeInt(u64, y, .little);
    }

    pub fn naturalNode(self: Writer, limbs: []const u32) !void {
        if (limbs.len != 0 and limbs[limbs.len - 1] == 0) return error.Malformed;
        try self.node(.natural, @backingInt(catalog.CallSort.natural));
        try self.out.writeInt(u64, limbs.len, .little);
        try self.out.writeSliceEndian(u32, limbs, .little);
    }

    pub fn recordHeader(self: Writer, product: usize) !void {
        try self.node(.record, product);
    }

    pub fn tail(self: Writer, site: usize, payload: bool) !void {
        try self.index(site);
        try self.out.writeByte(@intFromBool(payload));
        for (0..3) |_| try self.out.writeInt(u64, 0, .little);
    }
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

    fn flag(self: *Reader) !bool {
        return switch (try self.int(u8)) {
            0 => false,
            1 => true,
            else => error.Malformed,
        };
    }

    fn count(self: *Reader, limit: usize) !usize {
        const n = try self.int(u64);
        if (n > limit) return error.TooLarge;
        return @intCast(n);
    }

    fn tag(self: *Reader, comptime T: type) !T {
        return std.enums.fromInt(T, try self.int(u16)) orelse error.Unsupported;
    }

    fn local(self: *Reader, comptime Id: type) !Id {
        if (@typeInfo(Id).@"enum".mode != .nonexhaustive) @compileError("expected a local ID");
        return @fromBackingInt(try self.int(u32));
    }

    fn optionalU32(self: *Reader) !?u32 {
        return if (try self.flag()) try self.int(u32) else null;
    }

    pub fn nodeHeader(self: *Reader) !NodeHeader {
        return .{ .kind = try self.tag(catalog.TrialNode), .type_index = try self.int(u32) };
    }

    pub fn value(self: *Reader) !WireValue {
        return switch (try self.tag(catalog.TrialValue)) {
            .unit => .unit,
            .bit => .{ .bit = try self.flag() },
            .byte => .{ .byte = try self.int(u8) },
            .cell => .{ .cell = try self.int(u32) },
            .function => .{ .function = try self.int(u32) },
            .name => .{ .name = try self.int(u32) },
            .names => .{ .names = try self.int(u32) },
            .record => .{ .record = try self.int(u32) },
            .natural => .{ .natural = try self.int(u32) },
        };
    }

    pub fn frameHeader(self: *Reader, slot_limit: usize) !FrameHeader {
        const code = try self.local(catalog.BlockId);
        const pc = try self.int(u32);
        const dispatch: Dispatch = switch (try self.tag(catalog.TrialDispatch)) {
            .plain => .{ .plain = .{ .owner = try self.optionalU32() } },
            .handle => .{ .handle = .{
                .owner = try self.optionalU32(),
                .clause = try self.local(catalog.SlotId),
                .attachment = try self.int(u64),
            } },
            .perform => .{ .perform = .{
                .live = try self.flag(),
                .owner = try self.int(u32),
                .entered = if (try self.flag()) try self.local(catalog.SlotId) else null,
            } },
            .interpret => .{ .interpret = .{
                .owner = try self.optionalU32(),
                .clause = try self.local(catalog.SlotId),
                .attachment = try self.int(u64),
                .route = try self.tag(catalog.TrialRoute),
                .converting = try self.flag(),
            } },
        };
        return .{
            .code = code,
            .pc = pc,
            .dispatch = dispatch,
            .slot_count = try self.count(slot_limit),
        };
    }

    pub fn closureHeader(self: *Reader) !ClosureHeader {
        return .{
            .block = try self.local(catalog.BlockId),
            .has_capture = try self.flag(),
        };
    }

    pub fn cellAccess(self: *Reader) !catalog.TrialAccess {
        return self.tag(catalog.TrialAccess);
    }

    pub fn natural(self: *Reader, limit: usize) ![]align(1) const u32 {
        const n = try self.count(limit);
        if (n > self.rest.len / @sizeOf(u32)) return error.Malformed;
        const limbs = std.mem.bytesAsSlice(u32, try self.take(n * @sizeOf(u32)));
        if (n != 0 and limbs[n - 1] == 0) return error.Malformed;
        return limbs;
    }

    pub fn atom(self: *Reader) !u64 {
        return self.int(u64);
    }

    fn table(self: Reader, start: []const u8, len: usize) Table {
        return .{ .len = len, .reader = .{ .rest = start[0 .. start.len - self.rest.len] } };
    }
};

/// Inspect the envelope, profile, binding, and runtime reference before walking
/// any variable-length tables.
pub fn header(bytes: []const u8, max_bytes: usize) !Header {
    if (bytes.len > max_bytes) return error.TooLarge;
    if (bytes.len > literal.max_digest_bytes + 32) return error.TooLarge;
    const digest = try envelope.verify(.guest_cut, bytes);
    var r: Reader = .{ .rest = bytes[header_size..] };
    if (try r.int(u16) != catalog.open_profile) return error.Unsupported;
    const binding = try r.take(32);
    try r.expect(u16, @backingInt(catalog.Kind.runtime));
    try r.expect(u16, catalog.version);
    try r.expect(u16, catalog.open_profile);
    const runtime_digest = try r.take(32);
    return .{
        .digest = digest,
        .binding = binding[0..32].*,
        .runtime_digest = runtime_digest[0..32].*,
        .rest = r.rest,
    };
}

fn scanFrames(r: *Reader, frame_count: usize, value_limit: usize) !Table {
    const start = r.rest;
    var remaining = value_limit;
    for (0..frame_count) |_| {
        const frame = try r.frameHeader(remaining);
        remaining -= frame.slot_count;
        for (0..frame.slot_count) |_| _ = try r.value();
    }
    return r.table(start, frame_count);
}

const NodeScan = struct {
    table: Table,
    closures: usize,
    cells: usize,
    records: usize,
    limbs: usize,
};

fn scanNodes(r: *Reader, heap_nodes: usize, limit: usize) !NodeScan {
    const start = r.rest;
    var closures: usize = 0;
    var cells: usize = 0;
    var records: usize = 0;
    var limbs: usize = 0;
    for (0..heap_nodes) |_| {
        const hdr = try r.nodeHeader();
        switch (hdr.kind) {
            .continuation => return error.Malformed,
            .closure => {
                closures += 1;
                const closure = try r.closureHeader();
                if (closure.has_capture) _ = try r.value();
            },
            .cell => {
                cells += 1;
                _ = try r.cellAccess();
                _ = try r.value();
            },
            .name => {
                if (hdr.type_index != @backingInt(catalog.CallSort.name)) return error.Malformed;
                records += 1;
                _ = try r.atom();
            },
            .names => {
                if (hdr.type_index != @backingInt(catalog.CallSort.names)) return error.Malformed;
                records += 1;
                _ = try r.atom();
                _ = try r.atom();
            },
            .natural => {
                if (hdr.type_index != @backingInt(catalog.CallSort.natural)) return error.Malformed;
                records += 1;
                limbs += (try r.natural(limit - limbs)).len;
            },
            .record => {
                records += 1;
                _ = try r.value();
                _ = try r.value();
            },
        }
    }
    std.debug.assert(closures + cells + records == heap_nodes);
    return .{
        .table = r.table(start, heap_nodes),
        .closures = closures,
        .cells = cells,
        .records = records,
        .limbs = limbs,
    };
}

/// Parse the remainder of a profile-2 guest cut to exact EOF without program
/// lookups or allocations. Each table cursor spans only its validated rows.
pub fn parse(rest: []const u8, limits: Limits) !Parsed {
    if (rest.len > limits.max_bytes) return error.TooLarge;
    var r: Reader = .{ .rest = rest };
    const entry = try r.local(catalog.BlockId);
    _ = try r.tag(catalog.TrialPhase);
    _ = try r.tag(catalog.CallBody);
    if (try r.int(u16) != contract_version) return error.Unsupported;
    try r.expect(u64, 0);
    const import_count = try r.count(limits.max_imports);
    if (import_count > r.rest.len / import_name_bytes) return error.Malformed;
    const imports = try r.take(import_count * import_name_bytes);
    const root = try r.nodeHeader();
    if (root.kind != .continuation or root.type_index != 0) return error.Malformed;
    const node_count = try r.int(u64);
    if (node_count == 0) return error.Malformed;
    const max_nodes: u64 = @min(limits.max_nodes, std.math.maxInt(u32));
    if (node_count - 1 > max_nodes) return error.TooLarge;
    const heap_nodes: usize = @intCast(node_count - 1);
    const cont = try r.nodeHeader();
    if (cont.kind != .continuation) return error.Malformed;
    const installations = try r.int(u64);
    const frame_count = try r.count(limits.max_frames);
    if (frame_count == 0) return error.Malformed;
    const frames = try scanFrames(&r, frame_count, limits.max_values);
    const nodes = try scanNodes(&r, heap_nodes, limits.max_limbs);
    const pending_site = try r.local(catalog.ImportId);
    const pending_payload = try r.flag();
    for (0..3) |_| try r.expect(u64, 0);
    if (r.rest.len != 0) return error.Malformed;
    return .{
        .entry = entry,
        .entry_signature = @fromBackingInt(cont.type_index),
        .installations = installations,
        .imports = imports,
        .import_count = import_count,
        .frames = frames,
        .nodes = nodes.table,
        .closures = nodes.closures,
        .cells = nodes.cells,
        .records = nodes.records,
        .limbs = nodes.limbs,
        .pending_site = pending_site,
        .pending_payload = pending_payload,
    };
}
