const std = @import("std");
const Allocator = std.mem.Allocator;
const Fixed = std.heap.FixedBufferAllocator;

const Workspace = @This();

parent: Allocator,
fixed: ?Fixed = null,
capacity: usize = 0,

pub fn init(parent: Allocator) Workspace {
    const v = parent.vtable;
    if (v.alloc != Fixed.alloc or
        v.resize != Fixed.resize or
        v.remap != Fixed.remap or
        v.free != Fixed.free)
    {
        return .{ .parent = parent };
    }
    const region: *Fixed = @ptrCast(@alignCast(parent.ptr));
    const len = region.buffer.len - region.end_index;
    if (len == 0) return .{ .parent = parent };
    const memory = parent.rawAlloc(len, .@"1", @returnAddress()) orelse unreachable;
    return .{ .parent = parent, .fixed = Fixed.init(memory[0..len]), .capacity = len };
}

pub fn allocator(self: *Workspace) Allocator {
    if (self.fixed) |*region| return region.allocator();
    return self.parent;
}

pub fn temporary(self: *Workspace, comptime T: type, count: usize) Allocator.Error![]T {
    const region = if (self.fixed) |*f| f else return self.parent.alloc(T, count);
    if (count == 0) return &.{};
    const bytes = std.math.mul(usize, count, @sizeOf(T)) catch return error.OutOfMemory;
    const space = region.buffer;
    if (space.len < bytes) return error.OutOfMemory;
    const start = space.len - bytes;
    const padding = @intFromPtr(space.ptr + start) % @alignOf(T);
    if (start < padding or start - padding < region.end_index) return error.OutOfMemory;
    const at = start - padding;
    region.buffer.len = at;
    return @alignCast(std.mem.bytesAsSlice(T, space[at..][0..bytes]));
}

pub fn release(self: *Workspace, memory: anytype) void {
    if (self.fixed == null) self.parent.free(memory);
}

pub fn deinit(self: *Workspace) void {
    if (self.fixed) |region| {
        const memory = region.buffer.ptr[0..self.capacity];
        self.parent.rawFree(memory, .@"1", @returnAddress());
    }
}

pub fn finish(self: *Workspace, result: anytype) void {
    const region = self.fixed orelse return;
    result.allocator = self.parent;
    if (region.end_index == 0) return;
    const memory = region.buffer.ptr[0..self.capacity];
    if (!self.parent.rawResize(memory, .@"1", region.end_index, @returnAddress())) unreachable;
    result.storage = region.buffer[0..region.end_index];
    self.fixed = null;
}

pub fn keepBytes(self: *Workspace, bytes: []const u8) []const u8 {
    const region = self.fixed orelse return bytes;
    const retained = region.buffer[0..bytes.len];
    @memmove(retained, bytes);
    const memory = region.buffer.ptr[0..self.capacity];
    if (!self.parent.rawResize(memory, .@"1", bytes.len, @returnAddress())) unreachable;
    self.fixed = null;
    return retained;
}
