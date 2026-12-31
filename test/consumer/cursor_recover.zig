const std = @import("std");
const check = @import("check");
const Cursor = @import("run").context.Cursor;
const equal = std.testing.expectEqual;

fn hash(comptime hex: *const [64]u8) [32]u8 {
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch @compileError("invalid digest hex");
    return bytes;
}

const expected = Cursor.ExpectedPoint{
    .endpoint = .{
        .guest = .{
            .runtime = .{
                .binding = hash("4f80322f4db391116080b4a713c0be0428a93757b9f3b5d313ed75aac7c962e9"),
                .digest = hash("71b21fb67b768b53a4dc411d68b4f2a75d65b09bd24cb24ebe42d3bd3b37341c"),
            },
            .cut = hash("a03fdc97572cc8a22bffc68dad4a043cc0ee81e55760681da4b172fbd43f8214"),
        },
        .engine = hash("6cac96ffa642341ea668503481309c42d8165094f7cd972968d69afaafd90c94"),
        .command = .{
            .identity = 43,
            .answer = false,
            .capacity = .{ .frames = 1, .values = 4, .closures = 0, .cells = 0, .records = 0 },
            .initial_epoch = 7,
        },
        .steps = 2,
        .epoch = 9,
    },
    .digest = hash("ac0c799884acf66e30f41ec65f418312e5894ba33db661eb317ef47e9b905d21"),
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedFixture;
    var buf: [512 + 508 + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &buf);
    if (bytes.len <= 508 or bytes.len == buf.len) return error.InvalidFixture;
    const split = bytes.len - 508;
    const a = init.gpa;
    const runtime = expected.endpoint.guest.runtime;
    const program = try check.context.admit(a, bytes[0..split], runtime, .{});
    defer program.deinit();
    const cursor = try Cursor.restore(a, program, bytes[split..], expected, .{});
    defer cursor.deinit();
    @memset(&buf, 0);
    var fuel: usize = 6;
    const request = (try cursor.pump(&fuel)).request;
    try equal(3, fuel);
    try equal("request-input-01".*, request.name);
    try equal(true, request.payload);
    const dialog = try cursor.continuation();
    if (!try dialog.reply(request, true, &fuel)) return error.NoReply;
    const result = (try dialog.pump(&fuel)).returned;
    try equal(0, fuel);
    try std.Io.File.stdout().writeStreamingAll(init.io, &.{@intFromBool(result)});
}
