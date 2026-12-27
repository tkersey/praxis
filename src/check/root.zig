const std = @import("std");
const d = @import("praxis_data");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Kind = d.catalog.Kind;
const Digest = [Sha256.digest_length]u8;

pub const Identity = struct {
    binding: Digest,
    digest: Digest,

    pub fn eql(a: Identity, b: Identity) bool {
        return std.mem.eql(u8, &a.binding, &b.binding) and std.mem.eql(u8, &a.digest, &b.digest);
    }
};

pub const Limits = struct {
    max_bytes: usize = 64 << 20,
    max_states: usize = 1 << 20,
    max_edges: usize = 1 << 22,
};

const header_size = 48;
const finite_profile = d.catalog.finite_profile;
const binding_offset = header_size + 2;
const payload_offset = binding_offset + Sha256.digest_length;

const Writer = struct {
    hash: Sha256 = Sha256.init(.{}),
    out: ?[]u8,
    offset: usize = 0,

    fn init(kind: Kind, size: usize, out: ?[]u8) Writer {
        std.debug.assert(size >= header_size);
        if (out) |buf| std.debug.assert(buf.len == size);
        var w = Writer{ .out = out };
        w.put("PRAX");
        w.int(u16, d.catalog.version);
        w.int(u16, @backingInt(kind));
        w.int(u64, size - header_size);
        w.offset = header_size;
        return w;
    }

    fn put(w: *Writer, bytes: []const u8) void {
        w.hash.update(bytes);
        if (w.out) |out| {
            std.debug.assert(w.offset + bytes.len <= out.len);
            @memcpy(out[w.offset..][0..bytes.len], bytes);
        }
        w.offset += bytes.len;
    }

    fn int(w: *Writer, comptime T: type, value: T) void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, value, .little);
        w.put(&buf);
    }

    fn finish(w: *Writer) Digest {
        const digest = w.hash.finalResult();
        if (w.out) |out| {
            std.debug.assert(w.offset == out.len);
            @memcpy(out[16..header_size], &digest);
            std.debug.assert(std.mem.eql(u8, out[0..4], "PRAX"));
            std.debug.assert(read(u64, out, 8) == out.len - header_size);
            std.debug.assert(std.mem.eql(u8, out[16..header_size], &digest));
        }
        return digest;
    }
};

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn envelope(kind: Kind, bytes: []const u8) !Digest {
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], "PRAX")) return error.Malformed;
    if (read(u16, bytes, 4) != d.catalog.version) return error.Unsupported;
    if (read(u16, bytes, 6) != @backingInt(kind)) return error.WrongKind;
    if (read(u64, bytes, 8) != bytes.len - header_size) return error.Malformed;
    var hash = Sha256.init(.{});
    hash.update(bytes[0..16]);
    hash.update(bytes[header_size..]);
    const digest = hash.finalResult();
    if (!std.mem.eql(u8, bytes[16..header_size], &digest)) return error.BadDigest;
    std.debug.assert(std.mem.eql(u8, bytes[0..4], "PRAX"));
    std.debug.assert(read(u16, bytes, 4) == d.catalog.version);
    std.debug.assert(read(u16, bytes, 6) == @backingInt(kind));
    std.debug.assert(read(u64, bytes, 8) == bytes.len - header_size);
    std.debug.assert(std.mem.eql(u8, bytes[16..header_size], &digest));
    return digest;
}

const state_count_offset = payload_offset + 2;
const state_offset = state_count_offset + 8;
const state_size = 6;
const edge_size = 8;

const Layout = struct {
    states: usize,
    edges: usize,
    edge_offset: usize,
    size: usize,
    storage_size: usize,

    fn init(states: u64, actions: u16) !Layout {
        if (states == 0) return error.EmptyMachine;
        if (states > std.math.maxInt(u32)) return error.TooLarge;
        const edges = states * actions;
        if (edges > std.math.maxInt(u32)) return error.TooLarge;
        const edge_offset = state_offset + states * state_size + 8;
        const size = edge_offset + edges * edge_size;
        const storage = @alignOf(Storage) - 1 + @sizeOf(Storage) +
            states * @sizeOf(d.State) + edges * @sizeOf(d.Edge);
        if (@max(size, storage) > std.math.maxInt(usize)) return error.TooLarge;
        return .{
            .states = @intCast(states),
            .edges = @intCast(edges),
            .edge_offset = @intCast(edge_offset),
            .size = @intCast(size),
            .storage_size = @intCast(storage),
        };
    }
};

pub fn encodedSize(machine: d.Machine) !usize {
    const layout = try Layout.init(machine.states.len, machine.action_count);
    if (machine.edges.len != layout.edges) return error.InvalidShape;
    for (machine.edges) |edge| {
        if (edge.target >= layout.states) return error.InvalidClass;
    }
    return layout.size;
}

fn emit(machine: d.Machine, binding: Digest, size: usize, out: ?[]u8) Identity {
    std.debug.assert(machine.states.len > 0);
    std.debug.assert(machine.edges.len == machine.states.len * machine.action_count);
    std.debug.assert(size >= state_offset);
    var w = Writer.init(.runtime, size, out);
    w.int(u16, finite_profile);
    w.put(&binding);
    w.int(u16, machine.action_count);
    w.int(u64, machine.states.len);
    for (machine.states) |state| {
        w.int(u16, state.sort);
        w.int(u32, state.view);
    }
    w.int(u64, machine.edges.len);
    for (machine.edges) |edge| {
        w.int(u32, edge.output);
        w.int(u32, edge.target);
    }
    const id = Identity{ .binding = binding, .digest = w.finish() };
    if (out) |bytes| {
        std.debug.assert(bytes.len == size);
        std.debug.assert(read(u16, bytes, 6) == @backingInt(Kind.runtime));
        std.debug.assert(std.mem.eql(u8, bytes[binding_offset..payload_offset], &id.binding));
        std.debug.assert(std.mem.eql(u8, bytes[16..header_size], &id.digest));
    }
    return id;
}

pub fn identity(machine: d.Machine, binding: Digest) !Identity {
    return emit(machine, binding, try encodedSize(machine), null);
}

fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x < y) y - x < a.len else x - y < b.len;
}

pub fn encodeInto(machine: d.Machine, binding: Digest, out: []u8) ![]const u8 {
    const size = try encodedSize(machine);
    if (out.len < size) return error.ShortOutput;
    const dest = out[0..size];
    if (overlaps(dest, std.mem.sliceAsBytes(machine.states)) or
        overlaps(dest, std.mem.sliceAsBytes(machine.edges))) return error.Overlap;
    _ = emit(machine, binding, size, dest);
    return dest;
}

pub fn encode(alloc: Allocator, machine: d.Machine, binding: Digest) ![]u8 {
    const size = try encodedSize(machine);
    const bytes = try alloc.alloc(u8, size);
    _ = emit(machine, binding, size, bytes);
    return bytes;
}

const Storage = struct {
    allocator: Allocator,
    id: Identity,
    allocation: []u8,
    state_count: u32,
    action_count: u16,

    fn aligned(allocation: []u8) []align(@alignOf(Storage)) u8 {
        const offset = std.mem.alignPointerOffset(allocation.ptr, @alignOf(Storage)).?;
        return @alignCast(allocation[offset..]);
    }

    fn rows(self: *const Storage) struct { states: []d.State, edges: []d.Edge } {
        const bytes = aligned(self.allocation);
        const states: [*]d.State = @ptrCast(bytes[@sizeOf(Storage)..].ptr);
        const edges: [*]d.Edge = if (self.action_count == 0)
            &.{}
        else
            @ptrCast(states + self.state_count);
        return .{
            .states = states[0..self.state_count],
            .edges = edges[0 .. self.state_count * self.action_count],
        };
    }
};

pub const CheckedPlan = opaque {
    fn storage(self: *const CheckedPlan) *const Storage {
        return @ptrCast(@alignCast(self));
    }

    pub fn machine(self: *const CheckedPlan) d.Machine {
        const owner = self.storage();
        const rows = owner.rows();
        return .{ .action_count = owner.action_count, .states = rows.states, .edges = rows.edges };
    }

    pub fn identity(self: *const CheckedPlan) Identity {
        return self.storage().id;
    }

    pub fn deinit(self: *const CheckedPlan) void {
        const owner = self.storage();
        owner.allocator.free(owner.allocation);
    }
};

pub fn admit(
    alloc: Allocator,
    bytes: []const u8,
    expected: Identity,
    limits: Limits,
) !*const CheckedPlan {
    return admitWithin(
        alloc,
        bytes,
        expected,
        limits,
        std.math.maxInt(usize),
    ) catch |err| switch (err) {
        error.Exhausted => unreachable,
        else => |e| return e,
    };
}

/// A consumer can bound the number of rows it has resources to use.
/// Keep that budget separate from format limits and identity failures.
pub fn admitWithin(
    alloc: Allocator,
    bytes: []const u8,
    expected: Identity,
    limits: Limits,
    state_budget: usize,
) !*const CheckedPlan {
    if (bytes.len > limits.max_bytes) return error.LimitExceeded;
    const digest = try envelope(.runtime, bytes);
    if (bytes.len < state_offset) return error.Malformed;
    if (read(u16, bytes, header_size) != finite_profile) return error.Unsupported;
    const actions = read(u16, bytes, payload_offset);
    const layout = try Layout.init(read(u64, bytes, state_count_offset), actions);
    if (layout.states > limits.max_states or layout.edges > limits.max_edges) {
        return error.LimitExceeded;
    }
    if (layout.size != bytes.len or read(u64, bytes, layout.edge_offset - 8) != layout.edges)
        return error.InvalidShape;
    for (0..layout.edges) |i| {
        if (read(u32, bytes, layout.edge_offset + edge_size * i + 4) >= layout.states)
            return error.InvalidClass;
    }
    const actual = Identity{
        .binding = bytes[binding_offset..payload_offset].*,
        .digest = digest,
    };
    if (!actual.eql(expected)) return error.WrongPlan;
    if (layout.states > state_budget) return error.Exhausted;

    const allocation = try alloc.alloc(u8, layout.storage_size);
    const owner: *Storage = @ptrCast(Storage.aligned(allocation).ptr);
    owner.* = .{
        .allocator = alloc,
        .id = actual,
        .allocation = allocation,
        .state_count = @intCast(layout.states),
        .action_count = actions,
    };
    const rows = owner.rows();
    for (rows.states, 0..) |*state, i| {
        const at = state_offset + state_size * i;
        state.* = .{ .sort = read(u16, bytes, at), .view = read(u32, bytes, at + 2) };
    }
    for (rows.edges, 0..) |*edge, i| {
        const at = layout.edge_offset + edge_size * i;
        edge.* = .{ .output = read(u32, bytes, at), .target = read(u32, bytes, at + 4) };
    }
    std.debug.assert(owner.id.eql(expected));
    std.debug.assert(rows.states.len == layout.states);
    std.debug.assert(rows.edges.len == layout.edges);
    std.debug.assert(rows.states.len <= state_budget);
    return @ptrCast(owner);
}

pub const CutImage = struct {
    id: Identity,
    phase: u16,
    class: u32,

    const digest_offset = payload_offset + 2 + 2;
    const phase_offset = digest_offset + Sha256.digest_length;
    const tag_offset = phase_offset + 2;
    const class_offset = tag_offset + 2;
    pub const size = class_offset + 4;
    const payload_tag: u16 = 1;

    pub fn write(self: CutImage, out: []u8) ![]const u8 {
        if (out.len < size) return error.ShortOutput;
        const dest = out[0..size];
        var w = Writer.init(.guest_cut, size, dest);
        w.int(u16, finite_profile);
        w.put(&self.id.binding);
        w.int(u16, @backingInt(Kind.runtime));
        w.int(u16, d.catalog.version);
        w.put(&self.id.digest);
        w.int(u16, self.phase);
        w.int(u16, payload_tag);
        w.int(u32, self.class);
        const cut_digest = w.finish();
        std.debug.assert(dest.len == size);
        std.debug.assert(read(u16, dest, 6) == @backingInt(Kind.guest_cut));
        std.debug.assert(std.mem.eql(u8, dest[16..header_size], &cut_digest));
        std.debug.assert(std.mem.eql(u8, dest[binding_offset..payload_offset], &self.id.binding));
        std.debug.assert(std.mem.eql(u8, dest[digest_offset..phase_offset], &self.id.digest));
        return dest;
    }

    pub fn parse(bytes: []const u8) !CutImage {
        if (bytes.len != size) return error.Malformed;
        const cut_digest = try envelope(.guest_cut, bytes);
        if (read(u16, bytes, header_size) != finite_profile or
            read(u16, bytes, payload_offset + 2) != d.catalog.version or
            read(u16, bytes, tag_offset) != payload_tag) return error.Unsupported;
        if (read(u16, bytes, payload_offset) != @backingInt(Kind.runtime)) return error.WrongKind;
        const cut = CutImage{
            .id = .{
                .binding = bytes[binding_offset..payload_offset].*,
                .digest = bytes[digest_offset..phase_offset].*,
            },
            .phase = read(u16, bytes, phase_offset),
            .class = read(u32, bytes, class_offset),
        };
        std.debug.assert(bytes.len == size);
        std.debug.assert(std.mem.eql(u8, bytes[16..header_size], &cut_digest));
        std.debug.assert(std.mem.eql(u8, bytes[binding_offset..payload_offset], &cut.id.binding));
        std.debug.assert(std.mem.eql(u8, bytes[digest_offset..phase_offset], &cut.id.digest));
        return cut;
    }
};
