const std = @import("std");
const check = @import("check");
const Dialog = @import("run").context.Dialog;
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

fn digest(comptime hex: *const [64]u8) [32]u8 {
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch @compileError("invalid digest hex");
    return bytes;
}

const expected = check.Identity{
    .binding = digest("9f62dbafc54f2b7e1395e39adb688c7d9897f3b0fcb9d437bf966e8fc624803c"),
    .digest = digest("5026fea3cc5cf7d93190045317562b7f18ab36294943c320e8dad9cd5b050887"),
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedRuntimePath;
    const size = 351;
    var storage: [size + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &storage);
    if (bytes.len != size) return error.InvalidFixtureSize;
    const admit = check.context.admit;
    const program = try admit(init.gpa, bytes, expected, .{ .max_bytes = size });
    defer program.deinit();
    inline for (.{ "binding", "digest" }) |field| {
        var wrong = expected;
        @field(wrong, field)[0] ^= 1;
        try fails(error.IdentityMismatch, admit(init.gpa, bytes, wrong, .{}));
    }
    @memset(&storage, 0);
    const runtime = program.runtime() orelse return error.MissingRuntime;
    try equal(expected, runtime.identity);
    for (0..8) |i| {
        const input = i & 1 != 0;
        const names = [_]Dialog.Name{@splat(if (i & 4 != 0) 'x' else 'y')};
        const guest = try Dialog.start(init.gpa, program, input, &names, .{
            .frames = 2,
            .values = 11,
            .closures = 1,
            .cells = 1,
        });
        defer guest.deinit();
        var fuel: usize = 5;
        const request = switch (try guest.pump(&fuel)) {
            .request => |value| value,
            else => return error.ExpectedRequest,
        };
        try equal(names[0], request.name);
        try equal(input, request.payload);
        const answer = i & 2 != 0;
        try equal(false, try guest.reply(request, !answer, &fuel));
        fuel = 6;
        var other = request;
        other.payload = !input;
        try fails(error.WrongRequest, guest.reply(other, !answer, &fuel));
        try equal(Dialog.Progress{ .request = request }, try guest.pump(&fuel));
        try equal(true, try guest.reply(request, answer, &fuel));
        try equal(Dialog.Progress{ .returned = input != answer }, try guest.pump(&fuel));
        try equal(0, fuel);
        try fails(error.Finished, guest.pump(&fuel));
    }
    std.debug.print("Both guest bindings passed all four input and reply pairs.\n", .{});
}
