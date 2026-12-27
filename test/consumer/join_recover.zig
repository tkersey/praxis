const std = @import("std");
const data = @import("praxis_data");
const check = @import("check");
const run = @import("run");

fn digest(comptime hex: *const [64]u8) [32]u8 {
    return comptime blk: {
        var bytes: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, hex) catch @compileError("invalid digest hex");
        break :blk bytes;
    };
}

const expected = check.Identity{
    .binding = digest("fc2f2b35db0e3077da4ffba228c405144e1a7ca9fcb8a6f5be4d62c3b42de144"),
    .digest = digest("c55a69f301e07dd5e2dbadbd94c58a2fcef53a4c0c2095da3005162b8066d428"),
};

fn readCut(io: std.Io, plan: *const run.context.LatePlan, path: []const u8) !run.context.Late {
    var buf: [run.cut_size + 1]u8 = undefined;
    return run.context.Late.restore(plan, try std.Io.Dir.cwd().readFile(io, path, &buf));
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.ExpectedTwoCutsAndRuntime;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[3],
        init.gpa,
        .limited(6_061_060 + 1),
    );
    defer init.gpa.free(bytes);
    const plan = try run.context.admitLate(init.gpa, bytes, expected, .{});
    defer plan.deinit();
    const left = try readCut(init.io, plan, args[1]);
    const right = try readCut(init.io, plan, args[2]);
    var budget = data.DerivationLimits{};
    const index = try plan.prepareJoin(init.gpa, &budget);
    defer index.deinit();
    var scratch: [17]u8 = undefined;
    var ab = try left.join(right, index, &scratch);
    var ba = try right.join(left, index, &scratch);
    try ab.push(.b);
    try ba.push(.b);
    try std.testing.expectEqual(true, try ab.finish(193));
    try std.testing.expectEqual(false, try ba.finish(193));
    std.debug.print(
        "Joined two independent cuts in both orders. " ++
            "After appending b, classifier 193 accepts abb and rejects bab.\n",
        .{},
    );
}
