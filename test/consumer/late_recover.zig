const std = @import("std");
const check = @import("check");
const run = @import("run");
const Late = run.context.Late;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

fn digest(comptime hex: *const [64]u8) [32]u8 {
    return comptime blk: {
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, hex) catch @compileError("invalid digest hex");
        break :blk bytes;
    };
}

const expected = check.Identity{
    .binding = digest("f551158c94319bcb0c28d36d415b33937c8d4b8bef12ebd8d11f88bfde1390ac"),
    .digest = digest("d19a170ca2a2072e9c913c35218dc714db25ec2087251b9b63433b5167f5bc32"),
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSnapshotPath;
    const offset = 2 * run.cut_size;
    const fixture_size = offset + 518;
    var storage: [fixture_size + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &storage);
    if (bytes.len != fixture_size) return error.InvalidFixtureSize;
    const plan = try run.context.admitLate(init.gpa, bytes[offset..], expected, .{});
    defer plan.deinit();

    var ab = try Late.restore(plan, bytes[0..run.cut_size]);
    try ab.push(.b);
    try equal(true, try ab.finish(0));
    var ba = try Late.restore(plan, bytes[run.cut_size..offset]);
    try ba.push(.b);
    var buf: [run.cut_size]u8 = undefined;
    const bab = try ba.freeze(&buf);
    for ([_]bool{ false, true }, 0..) |answer, ordinal| {
        var trial = try Late.restore(plan, bab);
        try equal(answer, try trial.finish(@intCast(ordinal)));
        var sealed: [run.cut_size]u8 = undefined;
        var done = try Late.restore(plan, try trial.freeze(&sealed));
        try fails(error.Finished, done.push(.a));
        try fails(error.Finished, done.push(.b));
        try fails(error.Finished, done.finish(0));
        try fails(error.Finished, done.finish(1));
    }
    std.debug.print(
        "After recovery, classifier 193 accepts abb and rejects bab. " ++
            "Classifier 59 accepts the same saved bab.\n",
        .{},
    );
}
