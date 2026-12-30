const std = @import("std");
const control = @import("names.zig");
const Writer = std.Io.Writer;
const reject = std.testing.expectError;
const same = std.testing.expectEqualDeep;

fn body(out: *Writer, value: control.Body) !void {
    try out.writeByte(@intFromBool(value.accepted));
    try out.writeInt(u64, @backingInt(value.chosen), .little);
}

fn answer(out: *Writer, value: control.Answer) !void {
    try out.writeByte(switch (value.route) {
        .deep => 1,
        .bare => 2,
        .successor => 3,
    });
    try body(out, value.body);
}

fn observe(out: *Writer, result: control.Result) !void {
    try out.writeByte(result.performed.block);
    try out.writeByte(@intFromBool(result.performed.payload));
    try body(out, result.body);
    switch (result.resumed) {
        .deep => |original| {
            try out.writeByte(1);
            try answer(out, original);
        },
        .bare => |plain| {
            try out.writeAll(&.{ 0, 0 });
            try body(out, plain);
        },
        .successor => |next| {
            try out.writeAll(&.{ 2, @intFromBool(next.marker) });
            try body(out, next.body);
        },
    }
    try answer(out, result.answer);
    try out.writeByte(@intFromBool(result.answer.body.accepted));
}

fn replay(out: *Writer, pending: control.Pending, key: u64, pair: control.Pair) !void {
    for ([_]control.Route{ .deep, .bare, .successor }) |route| {
        var branch = try pending.fork(route);
        const before = branch;
        try reject(error.WrongRequest, branch.reply(key ^ 1, pair));
        try same(before, branch);
        const result = try branch.reply(key, pair);
        try same(pair, result.reply);
        try same(result, branch.result orelse return error.MissingResult);
        const finished = branch;
        try reject(error.AlreadyAnswered, branch.reply(key, pair));
        try reject(error.AlreadyAnswered, branch.fork(route));
        try same(finished, branch);
        try observe(out, result);
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) return error.ExpectedFramesAndInputs;
    const inputs = try std.json.parseFromSliceLeaky(control.Inputs, arena, args[2], .{});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(1 << 20));
    const frames = try std.json.parseFromSliceLeaky([]control.Request, arena, bytes, .{});
    @memset(bytes, 0);
    const pairs = try std.math.mul(usize, inputs.atoms.len, inputs.atoms.len);
    const expected_frames = try std.math.mul(usize, 3, pairs);
    if (frames.len != expected_frames) return error.WrongFrameCount;
    var buffer: [8192]u8 = undefined;
    var stream = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    for (frames) |frame| {
        const pending = try frame.wait();
        for (inputs.atoms) |x| {
            for (inputs.atoms) |y| {
                const pair = control.Pair{ .x = x, .y = y };
                try replay(&stream.interface, pending, inputs.occurrence, pair);
            }
        }
    }
    try stream.interface.flush();
}
