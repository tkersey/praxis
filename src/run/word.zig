const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Edge = struct { target: usize, match: u8 };
pub const Row = [2]Edge;

pub const Descriptor = struct {
    initial: usize = 0,
    rows: []const Row,
};

pub const Limits = struct {
    max_labels: usize = std.math.maxInt(usize),
    max_states: usize = std.math.maxInt(usize),
};

const Chunk = struct {
    previous: ?*align(1) Chunk,
    next: ?*align(1) Chunk = null,
    storage: []const u8,
    len: usize,
};

const Cursor = struct {
    rows: []align(1) const Row,
    chunk: ?*align(1) const Chunk,
    offset: usize = 0,
    control: usize = 0,
    matches: u8 = 0,
};

const State = struct {
    alloc: Allocator,
    remaining: usize,
    max_states: usize,
    first: ?*align(1) Chunk = null,
    last: ?*align(1) Chunk = null,
    phase: union(enum) { open, busy, scanning: Cursor, finished } = .open,

    // The allocator can synchronously call back into this word. Keep the
    // reservation until any failed allocation or validation has unwound.
    fn reserve(self: *align(1) State) !void {
        switch (self.phase) {
            .open => self.phase = .busy,
            .busy => return error.Busy,
            .scanning, .finished => return error.Finished,
        }
    }
};

/// Single owner. Keep borrowed inputs stable through each call. Deinitialize
/// once, outside calls and allocator callbacks. No alias survives disposal.
pub const Word = opaque {
    fn state(self: *Word) *align(1) State {
        return @ptrCast(self);
    }

    pub fn init(alloc: Allocator, limits: Limits) !*Word {
        const owner = try alloc.alignedCreate(State, .@"1");
        owner.* = .{
            .alloc = alloc,
            .remaining = limits.max_labels,
            .max_states = limits.max_states,
        };
        return @ptrCast(owner);
    }

    pub fn deinit(self: *Word) void {
        const owner = self.state();
        const alloc = owner.alloc;
        const phase = owner.phase;
        std.debug.assert(phase != .busy);
        owner.phase = .finished;
        if (phase == .scanning) alloc.free(phase.scanning.rows);
        var last = owner.last;
        while (last) |chunk| {
            last = chunk.previous;
            alloc.free(chunk.storage);
        }
        alloc.destroy(owner);
    }

    pub fn append(self: *Word, labels: []const u8) !void {
        const owner = self.state();
        try owner.reserve();
        defer owner.phase = .open;
        if (labels.len > owner.remaining) return error.Exhausted;
        if (labels.len == 0) return;

        const bytes = labels.len / 8 + @intFromBool(labels.len % 8 != 0);
        const storage = try owner.alloc.alloc(u8, @sizeOf(Chunk) + bytes);
        errdefer owner.alloc.free(storage);
        const bits = storage[@sizeOf(Chunk)..];
        @memset(bits, 0);
        for (labels, 0..) |label, i| {
            if (label != 'a' and label != 'b') return error.InvalidLetter;
            bits[i / 8] |= (label - 'a') << @intCast(i % 8);
        }
        const chunk: *align(1) Chunk = @ptrCast(storage.ptr);
        chunk.* = .{ .previous = owner.last, .storage = storage, .len = labels.len };
        if (owner.last) |last| last.next = chunk else owner.first = chunk;
        owner.last = chunk;
        owner.remaining -= labels.len;
    }

    pub fn begin(self: *Word, descriptor: Descriptor) !void {
        const owner = self.state();
        try owner.reserve();
        errdefer owner.phase = .open;
        if (descriptor.rows.len == 0 or descriptor.initial != 0) return error.InvalidClassifier;
        if (descriptor.rows.len > owner.max_states) return error.Exhausted;
        const rows = try owner.alloc.alignedAlloc(Row, .@"1", descriptor.rows.len);
        errdefer owner.alloc.free(rows);
        @memcpy(rows, descriptor.rows);
        for (rows) |row| {
            for (row) |edge| {
                if (edge.target >= rows.len or edge.match > 1) return error.InvalidClassifier;
            }
        }
        owner.phase = .{ .scanning = .{ .chunk = owner.first, .rows = rows } };
    }

    pub fn step(self: *Word, fuel: usize) !?bool {
        const owner = self.state();
        var cursor = switch (owner.phase) {
            .open => return error.NotStarted,
            .busy => return error.Busy,
            .finished => return error.Finished,
            .scanning => |active| active,
        };
        var remaining = fuel;
        while (cursor.chunk) |chunk| {
            if (remaining == 0) {
                owner.phase.scanning = cursor;
                return null;
            }
            const byte = chunk.storage[@sizeOf(Chunk) + cursor.offset / 8];
            const letter = (byte >> @intCast(cursor.offset % 8)) & 1;
            const edge = cursor.rows[cursor.control][letter];
            cursor.control = edge.target;
            cursor.matches = @min(2, cursor.matches + edge.match);
            cursor.offset += 1;
            if (cursor.offset == chunk.len) {
                cursor.chunk = chunk.next;
                cursor.offset = 0;
            }
            remaining -= 1;
        }
        owner.phase = .finished;
        owner.alloc.free(cursor.rows);
        return cursor.matches == 2;
    }
};
