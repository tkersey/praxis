const std = @import("std");
const check = @import("check");
const run = @import("run");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[1].len != 128) return error.InvalidInput;
    var expected: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, args[1]);
    const id = check.Identity{ .binding = expected[0..32].*, .digest = expected[32..].* };
    var bytes: [512]u8 = undefined;
    const image = try std.fmt.hexToBytes(&bytes, args[2]);
    const plan = try check.admit(init.gpa, image, id, .{
        .max_bytes = bytes.len,
        .max_states = 7,
        .max_edges = 28,
    });
    defer plan.deinit();
    const start = try run.enter(plan, .{ .identity = id, .class = 0 });
    var active: ?run.Cut = start;
    var saved: [run.cut_size]u8 = undefined;
    var buffer: [128]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    while (true) { // tiger: event-loop -- serve commands until the custodian closes stdin.
        const command = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        var reply: u8 = 4;
        switch (command) {
            '0'...'3' => {
                const cut = active orelse try run.restore(plan, &saved);
                const next = try run.step(plan, cut, command - '0');
                if (next.output > 4) return error.InvalidProtocol;
                active = next.cut;
                reply = @intCast(next.output);
            },
            '4', '5' => {
                if (active) |cut| _ = try run.freeze(plan, cut, &saved);
                active = if (command == '4') null else try run.restore(plan, &saved);
            },
            '6' => active = start,
            else => return error.InvalidCommand,
        }
        try std.Io.File.stdout().writeStreamingAll(init.io, &.{'0' + reply});
    }
}
