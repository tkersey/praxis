const std = @import("std");
const run = @import("run");
const check = @import("check");

fn execute(record: []const u8, comptime width: usize) ![width]u8 {
    const answers = if (width == 8) 4 else 5;
    const id = check.Identity{ .binding = record[0..32].*, .digest = record[32..64].* };
    var storage: [512]u8 = undefined;
    var region = std.heap.FixedBufferAllocator.init(&storage);
    const plan = try check.admit(region.allocator(), record[64 + width ..], id, .{
        .max_bytes = 100 + 6 * answers,
        .max_states = answers,
        .max_edges = 0,
    });
    defer plan.deinit();
    const machine = plan.machine();
    if (machine.action_count != 0) return error.UnexpectedMove;
    var seen: [answers]bool = @splat(false);
    var outputs: [width]u8 = @splat(255);
    for (record[64..][0..width], &outputs) |class, *output| {
        if (class == 255) continue;
        const entry = try run.enter(plan, .{ .identity = id, .class = class });
        const state = try run.view(plan, entry);
        if (state.sort != 0 or state.view >= answers) return error.InvalidAnswer;
        output.* = @intCast(state.view);
        seen[class] = true;
    }
    for (seen[0..machine.states.len]) |visited| if (!visited) return error.UnreachableRow;
    return outputs;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1) return recover(init.io, 8);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--chains")) return recover(init.io, 64);
    return error.InvalidMode;
}

fn recover(io: std.Io, comptime width: usize) !void {
    var input: [4096]u8 = undefined;
    var output: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &input);
    var writer = std.Io.File.stdout().writerStreaming(io, &output);
    while (reader.interface.takeByte()) |size| {
        const record = try reader.interface.take(64 + width + @as(usize, size));
        try writer.interface.writeAll(&try execute(record, width));
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try writer.interface.flush();
}
