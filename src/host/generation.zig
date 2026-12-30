const std = @import("std");

var generation_mutex: std.atomic.Mutex = .unlocked;
var last_generation: u64 = 0;

pub fn issue() !u64 {
    while (!generation_mutex.tryLock()) std.atomic.spinLoopHint();
    defer generation_mutex.unlock();
    last_generation = try std.math.add(u64, last_generation, 1);
    return last_generation;
}
