const std = @import("std");
const Build = std.Build;
const pin = std.mem.trim(u8, @embedFile(".zigversion"), " \n");
comptime {
    if (!std.mem.eql(u8, @import("builtin").zig_version_string, pin))
        @compileError("Praxis requires Zig " ++ pin ++ ". Select that toolchain and retry.");
}

fn runTests(b: *Build, suite: *Build.Step, root: *Build.Module) void {
    const test_bin = b.addTest(.{ .root_module = root });
    const run = b.addRunArtifact(test_bin);
    suite.dependOn(&run.step);
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const data = b.addModule("praxis_data", .{ .root_source_file = b.path("src/data/root.zig"), .target = target, .optimize = optimize });
    const lib = b.addModule("praxis", .{ .root_source_file = b.path("src/praxis.zig"), .target = target, .optimize = optimize });
    lib.addImport("praxis_data", data);
    const law = b.createModule(.{ .root_source_file = b.path("src/law/root.zig"), .target = target, .optimize = optimize });
    law.addImport("praxis_data", data);
    lib.addImport("law", law);
    const language = b.createModule(.{ .root_source_file = b.path("src/language/root.zig"), .target = target, .optimize = optimize });
    language.addImport("praxis_data", data);
    language.addImport("law", law);
    lib.addImport("language", language);
    const derive = b.createModule(.{ .root_source_file = b.path("src/derive/root.zig"), .target = target, .optimize = optimize });
    derive.addImport("praxis_data", data);
    derive.addImport("law", law);
    lib.addImport("derive", derive);
    const oracle = b.createModule(.{ .root_source_file = b.path("test/oracle/bits.zig"), .target = target, .optimize = optimize });
    const check = b.step("check", "Check formatting, imports, inventory and downstream use");
    const fmt = b.addFmt(.{ .paths = &.{ b.path("src"), b.path("test"), b.path("build.zig"), b.path("build.zig.zon") }, .check = true });
    check.dependOn(&fmt.step);
    const audit = b.addSystemCommand(&.{ "sh", "tools/check.sh" });
    audit.setCwd(b.path("."));
    check.dependOn(&audit.step);
    const consumer = b.createModule(.{ .root_source_file = b.path("test/consumer/main.zig"), .target = target, .optimize = optimize });
    consumer.addImport("praxis", lib);
    consumer.addImport("praxis_data", data);
    runTests(b, check, consumer);
    const all = b.step("test", "Run deterministic offline tests");
    const kernel = b.step("test-kernel", "Check finite completion");
    const boundary = b.step("test-boundary", "Check open terms and decoders");
    const lineage = b.step("test-lineage", "Check replay and state histories");
    for ([_]*Build.Step{ kernel, boundary, lineage }) |s| all.dependOn(s);
    const reference = b.step("test-oracle", "Run the literal source semantics in isolation");
    runTests(b, reference, oracle);
    for ([_]*Build.Step{ kernel, boundary, lineage }) |s| s.dependOn(reference);
    const Suite = struct { *Build.Step, []const u8 };
    for ([_]Suite{ .{ kernel, "finite" }, .{ boundary, "boundary" } }) |suite| {
        const root = b.createModule(.{ .root_source_file = b.path(b.fmt("test/cases/{s}.zig", .{suite[1]})), .target = target, .optimize = optimize });
        root.addImport("praxis", lib);
        root.addImport("oracle", oracle);
        root.addImport("praxis_data", data);
        runTests(b, suite[0], root);
    }
    all.dependOn(check);
    b.default_step.dependOn(check);
}
