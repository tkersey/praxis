const std = @import("std");
const builtin = @import("builtin");
const p = @import("praxis");
const Late = p.run.context.Late;

fn now(io: std.Io) std.Io.Timestamp {
    return .now(io, .awake);
}

const Sample = struct {
    target: []const u8,
    family: []const u8,
    source: p.law.context.Late,
    image: *const p.compiler.context.LateImage,
    cut_bytes: usize,
    compile_work: u64,
    pushes: usize,
    first_answer: bool,
    trials: usize,
    accepted: usize,
    compile_ns: i96,
    admit_ns: i96,
    push_ns: i96,
    freeze_ns: i96,
    first_restore_ns: i96,
    restore_finish_ns: i96,
};

fn writeSample(alloc: std.mem.Allocator, io: std.Io, sample: Sample) !void {
    const report = sample.image.report;
    const json = try std.json.Stringify.valueAlloc(alloc, .{
        .version = 1,
        .zig = builtin.zig_version_string,
        .target = sample.target,
        .mode = @tagName(builtin.mode),
        .program = "Praxis/LateMatch/1",
        .family = sample.family,
        .controls = sample.source.controls,
        .classifiers = sample.source.tables.len,
        .binding = std.fmt.bytesToHex(sample.image.expected.binding, .lower),
        .runtime_digest = std.fmt.bytesToHex(sample.image.expected.digest, .lower),
        .raw_states = report.raw_states,
        .raw_edges = report.raw_states * (2 + sample.source.tables.len),
        .rounds = report.rounds,
        .open = report.states - 1,
        .states = report.states,
        .edges = report.edges,
        .runtime_bytes = sample.image.bytes.len,
        .cut_bytes = sample.cut_bytes,
        .proof_bytes = report.proof_bytes,
        .frontier_bytes = report.frontier_bytes,
        .compile_work = sample.compile_work,
        .prefix = "bab",
        .padding_letter = "a",
        .pushes = sample.pushes,
        .first_selector = 0,
        .first_answer = sample.first_answer,
        .restore_finish_trials = sample.trials,
        .selector_order = "round_robin_from_zero",
        .accepted = sample.accepted,
        .compile_ns = sample.compile_ns,
        .admit_ns = sample.admit_ns,
        .push_ns = sample.push_ns,
        .freeze_ns = sample.freeze_ns,
        .first_restore_ns = sample.first_restore_ns,
        .restore_finish_ns = sample.restore_finish_ns,
    }, .{});
    defer alloc.free(json);
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, json);
    try stdout.writeStreamingAll(io, "\n");
}

fn measure(
    init: std.process.Init,
    target: []const u8,
    family: []const u8,
    source: p.law.context.Late,
) !void {
    const io = init.io;
    const alloc = init.gpa;
    var limits = p.data.DerivationLimits{};
    const budget = limits.max_work;
    const start = now(io);
    var image = try p.compiler.context.compileLate(alloc, source, &limits);
    defer image.deinit();
    const issued = now(io);
    const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
    defer plan.deinit();
    const admitted = now(io);

    const pushes = 65_536;
    var state = Late.initial(plan);
    for (0..pushes) |i| try state.push(if (i == 0 or i == 2) .b else .a);
    const ingested = now(io);
    var buffer: [p.run.cut_size]u8 = undefined;
    const saved = try state.freeze(&buffer);
    const frozen = now(io);

    var first = try Late.restore(plan, saved);
    const restored = now(io);
    const first_answer = try first.finish(0);
    const trials = 4096;
    var accepted: usize = 0;
    const repeat = now(io);
    for (0..trials) |i| {
        std.mem.doNotOptimizeAway(&buffer);
        var trial = try Late.restore(plan, saved);
        accepted += @intFromBool(try trial.finish(@intCast(i % source.tables.len)));
    }
    const end = now(io);
    try writeSample(alloc, io, .{
        .target = target,
        .family = family,
        .source = source,
        .image = &image,
        .cut_bytes = saved.len,
        .compile_work = budget - limits.max_work,
        .pushes = pushes,
        .first_answer = first_answer,
        .trials = trials,
        .accepted = accepted,
        .compile_ns = start.durationTo(issued).toNanoseconds(),
        .admit_ns = issued.durationTo(admitted).toNanoseconds(),
        .push_ns = admitted.durationTo(ingested).toNanoseconds(),
        .freeze_ns = ingested.durationTo(frozen).toNanoseconds(),
        .first_restore_ns = frozen.durationTo(restored).toNanoseconds(),
        .restore_finish_ns = repeat.durationTo(end).toNanoseconds(),
    });
}

pub fn main(init: std.process.Init) !void {
    const target = try builtin.target.zigTriple(init.gpa);
    defer init.gpa.free(target);
    var tables: [256]u8 = undefined;
    for (&tables, 0..) |*id, i| id.* = @intCast(i);
    try measure(init, target, "193", .{ .tables = &.{193} });
    try measure(init, target, "193,59", .{ .tables = &.{ 193, 59 } });
    try measure(init, target, "pure", .{ .controls = 1, .tables = tables[0..4] });
    try measure(init, target, "full", .{ .tables = &tables });
}
