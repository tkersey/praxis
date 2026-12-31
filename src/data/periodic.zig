const std = @import("std");

pub const Op = enum { keep, up, pred, reset };
pub const Site = struct {
    width: u8,
    down: bool = true,
    grant: ?u8 = null,
};
pub const Source = struct {
    sites: []const Site,
    initial: u8,
    cleanup: [2]Op = .{ .keep, .up },
    read: []const u8 = &.{ 0, 1 },
};

pub const Sort = struct { site: u8, remaining: u8, depth: u8 };
pub const none = std.math.maxInt(u32);
pub const Cell = struct {
    sort: Sort,
    read: u8,
    up: u32,
    down: u32 = none,
    ret: u32 = none,
};

pub const Layer = struct { sort: Sort, rows: []const []const u32 };
pub const Proof = struct { layers: []const Layer, cells: []const Cell };
pub const Machine = struct {
    storage: []u8,
    entries: []const u32,
    cells: []const Cell,

    pub fn deinit(self: *Machine, alloc: std.mem.Allocator) void {
        alloc.free(self.storage);
        self.* = undefined;
    }
};

pub const Step = enum { up, down, ret, read };

pub fn checkBacking(alloc: std.mem.Allocator, comptime T: type, count: usize) !void {
    const Fixed = std.heap.FixedBufferAllocator;
    const request = alloc.vtable.alloc;
    var empty = Fixed.init(&.{});
    if (request != Fixed.alloc and request != empty.threadSafeAllocator().vtable.alloc) return;
    const fixed: *Fixed = @ptrCast(@alignCast(alloc.ptr));
    const max = std.math.maxInt(usize);
    if (request == Fixed.alloc and fixed.buffer.len > max - @intFromPtr(fixed.buffer.ptr))
        return error.OutOfMemory;
    const cursor = if (request == Fixed.alloc) fixed.end_index else fixed.buffer.len;
    const need = @as(u128, count) * @sizeOf(T) + (@alignOf(T) - 1);
    if (need > max - cursor) return error.OutOfMemory;
}
