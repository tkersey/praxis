const std = @import("std");
const check = @import("check");
const run = @import("run");
const data = @import("praxis_data");
const equal = std.testing.expectEqual;
const fails = std.testing.expectError;

fn identity(comptime binding: *const [64]u8, comptime digest: *const [64]u8) check.Identity {
    @setEvalBranchQuota(2000);
    var id: check.Identity = undefined;
    _ = std.fmt.hexToBytes(&id.binding, binding) catch @compileError("invalid digest hex");
    _ = std.fmt.hexToBytes(&id.digest, digest) catch @compileError("invalid digest hex");
    return id;
}

const expected = [_]check.Identity{
    identity(
        "93cd92d0368c399c1261e4182af33c1582efdf24655de5dc1e3dc3c7e567917b",
        "c6d421bb278f30b65ecdfa631958e984928802147358a11c2ed3cd3baa2a1c87",
    ),
    identity(
        "e352db009528433e1251f04d38723341ea0e8059d062ab3b127af924cc1a99dd",
        "115e8abfb065f6f88e7306fb819a7f4e29310a89c3057d9e576135670bb37e21",
    ),
    identity(
        "188c18748b8d4951b6046cef8d0c50061d0d60398dece002fdc4e9122751ad09",
        "cb8d59a4458a2299b3781947102400c38c80ff268e2943fb4f2f19f7a3a92e1f",
    ),
    identity(
        "7b9e48ef975bcdee054c3fcf0a99c4ce671270b9e7e7974d0aef6d9b39ff6c74",
        "d30ca15e28e2dd5d25002813fcf81de148e8e2eaa732e9ae18c7c39ea71fbc02",
    ),
    identity(
        "1906088efc571c6af89baea6c6a0bd08fc69c80ac205ccbae34d03f98f39a63f",
        "7ed7039de80d71aee754691406b1621b3d505c625224d3fb8d273cd69d524912",
    ),
    identity(
        "9ef361f0d86795ce122086ef386d4c6473cf509bd06712afaa725f8b1aa72084",
        "c60e94a21ae7789182178e833245d571d9ea48fdf13ace86055ef9dddfb37dc5",
    ),
};

fn receipt(profile: usize, receiver: u16, state: u16) u32 {
    const unavailable = profile / 2;
    const route = if (receiver != unavailable) receiver else if (state == 0) 1 - receiver else 2;
    const rank = route - @as(u16, @intFromBool(route > unavailable));
    return 2 + rank + (if (profile & 1 != 0) 2 * receiver else 0);
}

fn phase(plan: *const check.CheckedPlan, cut: run.Cut, sort: u16) !void {
    try equal(data.State{ .sort = sort, .view = 0 }, try run.view(plan, cut));
    for (0..4) |action| {
        if ((sort == 3 and action < 2) or (sort == 4 and action >= 2)) continue;
        try equal(run.Step{ .cut = cut, .output = 0 }, try run.step(plan, cut, @intCast(action)));
    }
    try fails(error.InvalidAction, run.step(plan, cut, 4));
}

fn invoke(plan: *const check.CheckedPlan, start: run.Cut, receiver: u16, state: u16) !u32 {
    try phase(plan, start, 3);
    const selected = try run.step(plan, start, receiver);
    try equal(1, selected.output);
    try phase(plan, selected.cut, 4);
    const reply = try run.step(plan, selected.cut, 2 + state);
    try phase(plan, reply.cut, 5);
    return reply.output;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedSnapshotPath;
    const offset = run.cut_size + 8;
    const width = offset + 252;
    const size = expected.len * width;
    var storage: [size + 1]u8 = undefined;
    const bytes = try std.Io.Dir.cwd().readFile(init.io, args[1], &storage);
    if (bytes.len != size) return error.InvalidFixtureSize;
    for (expected, 0..) |id, profile| {
        const record = bytes[width * profile ..][0..width];
        const saved = record[0..run.cut_size];
        const first = record[run.cut_size..offset];
        const image = record[offset..];
        const other = profile ^ 1;
        try fails(error.WrongPlan, check.admit(init.gpa, image, expected[other], .{}));
        const foreign = bytes[width * other ..][0..run.cut_size];
        for (0..16) |bits| {
            const plan = try check.admit(init.gpa, image, id, .{});
            defer plan.deinit();
            if (bits == 0) try fails(error.WrongPlan, run.restore(plan, foreign));
            const receiver: u16 = @intCast(bits & 1);
            const a: u16 = @intCast((bits >> 1) & 1);
            const b: u16 = @intCast((bits >> 2) & 1);
            const start = try run.restore(plan, saved);
            const cold = bits & 8 == 0;
            const proposal = if (cold) first[bits & 7] else try invoke(plan, start, receiver, a);
            try equal(receipt(profile, receiver, a), proposal);
            try equal(receipt(profile, 1 - receiver, b), try invoke(plan, start, 1 - receiver, b));
            var after: [run.cut_size]u8 = undefined;
            try std.testing.expectEqualSlices(u8, saved, try run.freeze(plan, start, &after));
        }
    }
}
