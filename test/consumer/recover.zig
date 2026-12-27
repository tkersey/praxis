const std = @import("std");
const check = @import("check");
const run = @import("run");
const data = @import("praxis_data");
const equal = std.testing.expectEqual;

fn unchanged(plan: *const check.CheckedPlan, cut: run.Cut, action: u16, output: u32) !void {
    const result = try run.step(plan, cut, action);
    try equal(output, result.output);
    try equal(cut, result.cut);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedTrustedFixturePath;
    const plan_offset = 64 + run.cut_size;
    const limits = check.Limits{};
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        init.io,
        args[1],
        init.gpa,
        .limited(plan_offset + limits.max_bytes),
    );
    defer init.gpa.free(bytes);
    if (bytes.len <= plan_offset) return error.IncompleteCheckpoint;
    const trusted_producer_identity = check.Identity{
        .binding = bytes[0..32].*,
        .digest = bytes[32..64].*,
    };
    const plan = try check.admit(init.gpa, bytes[plan_offset..], trusted_producer_identity, limits);
    defer plan.deinit();

    const open = try run.restore(plan, bytes[64..plan_offset]);
    try equal(data.State{ .sort = 0, .view = 1 }, try run.view(plan, open));
    try unchanged(plan, open, 15, 5);
    const armed = try run.step(plan, open, 0);
    try equal(1, armed.output);
    try equal(data.State{ .sort = 1, .view = 16 }, try run.view(plan, armed.cut));
    try unchanged(plan, armed.cut, 0, 1);
    const done = try run.step(plan, armed.cut, 4);
    try equal(7, done.output);
    try equal(data.State{ .sort = 2, .view = 17 }, try run.view(plan, done.cut));

    var saved: [run.cut_size]u8 = undefined;
    const restored = try run.restore(plan, try run.freeze(plan, done.cut, &saved));
    try equal(done.cut, restored);
    try unchanged(plan, restored, 0, 1);
    try unchanged(plan, restored, 1, 3);
    try unchanged(plan, restored, 4, 7);
    try unchanged(plan, restored, 5, 3);
    try unchanged(plan, restored, 15, 4);
}
