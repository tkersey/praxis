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

fn hostModule(b: *Build, path: []const u8, mode: std.builtin.OptimizeMode) *Build.Module {
    return b.createModule(.{ .root_source_file = b.path(path), .target = b.graph.host, .optimize = mode, .link_libc = true });
}

fn tooling(b: *Build, mode: std.builtin.OptimizeMode) *Build.Step {
    const tools = b.step("tools", "Install the offline reference and measurement tools");
    const reference = b.addExecutable(.{ .name = "praxis-reference", .root_module = hostModule(b, "tools/reference.zig", mode) });
    const measure = b.addExecutable(.{ .name = "praxis-measure", .root_module = hostModule(b, "tools/measure.zig", mode) });
    for ([_]*Build.Step.Compile{ reference, measure }) |exe| tools.dependOn(&b.addInstallArtifact(exe, .{}).step);

    const tests = b.step("test-tools", "Check fixture provenance, isolated builds and benchmark answers");
    const inventory = b.addRunArtifact(reference);
    inventory.has_side_effects = true;
    inventory.setCwd(b.path("."));
    tests.dependOn(&inventory.step);
    const driver = b.addExecutable(.{ .name = "test-driver", .root_module = hostModule(b, "tools/driver.zig", mode) });
    const paths = b.addOptions();
    paths.addOptionPathUntracked("source", b.path("."));
    paths.addOptionPathUntracked("scratch", Build.LazyPath.cache_root.path(b, "tmp"));
    paths.addOptionPath("measure", measure.getEmittedBin());
    paths.addOptionPath("driver", driver.getEmittedBin());
    const probe = hostModule(b, "tools/test.zig", mode);
    probe.addOptions("test_paths", paths);
    const run = b.addRunArtifact(b.addTest(.{ .root_module = probe }));
    run.has_side_effects = true;
    // The generated paths and the caller's PATH share the invocation directory.
    tests.dependOn(&run.step);
    return tests;
}

// The host may receive an absolute cache path. The guest sees only the
// file name inside the preopened directory, regardless of the cache root.
const Input = struct {
    file: Build.LazyPath,
    name: []const u8,

    fn output(run: *Build.Step.Run, name: []const u8, group: ?*Build.Step.WriteFile) Input {
        const file = run.addOutputFileArg2(name, .{});
        return .{ .file = if (group) |dir| dir.addCopyFile(file, name) else file, .name = name };
    }
};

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
    const check = b.createModule(.{ .root_source_file = b.path("src/check/root.zig"), .target = target, .optimize = optimize });
    check.addImport("praxis_data", data);
    lib.addImport("check", check);
    const simulation = b.createModule(.{ .root_source_file = b.path("src/check/boolean.zig"), .target = target, .optimize = optimize });
    simulation.addImport("praxis_data", data);
    simulation.addImport("law", law);
    lib.addImport("simulation", simulation);
    const run = b.createModule(.{ .root_source_file = b.path("src/run/root.zig"), .target = target, .optimize = optimize });
    run.addImport("praxis_data", data);
    run.addImport("check", check);
    lib.addImport("run", run);
    const host = b.createModule(.{ .root_source_file = b.path("src/host/root.zig"), .target = target, .optimize = optimize });
    host.addImport("praxis_data", data);
    host.addImport("check", check);
    host.addImport("run", run);
    lib.addImport("host", host);
    const conventional = b.createModule(.{ .root_source_file = b.path("test/conventional/root.zig"), .target = target, .optimize = optimize });
    const oracle = b.createModule(.{ .root_source_file = b.path("test/oracle/bits.zig"), .target = target, .optimize = optimize });
    const audit_step = b.step("check", "Check formatting, imports, inventory and downstream use");
    const outputs = [_]Build.LazyPath{ Build.LazyPath.cache_root, b.graph.path(.global_cache, ""), b.graph.path(.install_bin, "") };
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("apps"), b.path("test"), b.path("tools"), b.path("build.zig"), b.path("build.zig.zon") },
        .exclude_paths = &outputs,
        .check = true,
    });
    audit_step.dependOn(&fmt.step);
    const audit_root = b.createModule(.{ .root_source_file = b.path("tools/check.zig"), .target = b.graph.host, .optimize = optimize });
    const audit = b.addRunArtifact(b.addTest(.{ .root_module = audit_root }));
    audit.has_side_effects = true;
    audit_step.dependOn(&audit.step);
    const consumer = b.createModule(.{ .root_source_file = b.path("test/consumer/main.zig"), .target = target, .optimize = optimize });
    consumer.addImport("praxis", lib);
    consumer.addImport("praxis_data", data);
    runTests(b, audit_step, consumer);
    const all = b.step("test", "Run deterministic offline tests");
    all.dependOn(tooling(b, optimize));
    all.dependOn(&audit.step);
    const kernel = b.step("test-kernel", "Check finite completion");
    const boundary = b.step("test-boundary", "Check open terms and decoders");
    const lineage = b.step("test-lineage", "Check replay and state histories");
    for ([_]*Build.Step{ kernel, boundary, lineage }) |s| all.dependOn(s);
    const reference = b.step("test-oracle", "Run the literal source semantics in isolation");
    runTests(b, reference, oracle);
    for ([_]*Build.Step{ kernel, boundary, lineage }) |s| s.dependOn(reference);
    const context = b.step("test-context", "Check finite witnesses for retained context");
    context.dependOn(reference);
    const fixture_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("apps/fixture.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const publication = b.addRunArtifact(fixture_test);
    // std.testing.tmpDir creates its scratch directory relative to the process.
    publication.setCwd(.cache_root);
    context.dependOn(&publication.step);
    all.dependOn(context);
    const strategy = b.step("test-strategy", "Check decentralized strategies and probes");
    const stream = b.step("test-stream", "Check delayed interpretation and change of handler");
    const protocol = b.step("test-protocol", "Check serialized runtime against source histories");
    runTests(b, lineage, conventional);
    kernel.dependOn(protocol);
    lineage.dependOn(protocol);
    all.dependOn(strategy);
    all.dependOn(stream);
    const Suite = struct { *Build.Step, []const u8 };
    const suites = [_]Suite{
        .{ kernel, "finite" },
        .{ kernel, "transposition" },
        .{ boundary, "boundary" },
        .{ boundary, "amendments" },
        .{ strategy, "strategy" },
        .{ stream, "stream" },
        .{ protocol, "lineage" },
        .{ lineage, "scoped" },
        .{ lineage, "owner" },
        .{ lineage, "wire" },
        .{ context, "context_late" },
        .{ context, "context_issue" },
        .{ context, "context_stream" },
        .{ context, "context_join" },
        .{ context, "context_action" },
        .{ context, "context_support" },
        .{ context, "context_refinement" },
        .{ context, "context_choice" },
        .{ context, "context_coordination" },
        .{ context, "context_routes" },
        .{ context, "context_word" },
    };
    var paths: [suites.len][]const u8 = undefined;
    for (suites, &paths) |suite, *registered| {
        const path = b.fmt("test/cases/{s}.zig", .{suite[1]});
        registered.* = path;
        const root = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
        root.addImport("praxis", lib);
        root.addImport("oracle", oracle);
        root.addImport("conventional", conventional);
        root.addImport("praxis_data", data);
        runTests(b, suite[0], root);
    }

    const suite_list = b.addOptions();
    suite_list.addOption([]const []const u8, "suites", &paths);
    suite_list.addOptionPathUntracked("source", b.path("."));
    for (outputs, [_][]const u8{ "local", "global", "bin" }) |output, name|
        suite_list.addOptionPathUntracked(name, output);
    audit_root.addOptions("suite_list", suite_list);

    const demo = b.step("demo", "Compile a fresh open program and continue in an isolated process");
    const driver = b.createModule(.{ .root_source_file = b.path("apps/demo.zig"), .target = target, .optimize = optimize });
    driver.addImport("praxis", lib);
    const producer = b.addExecutable(.{ .name = "praxis-demo", .root_module = driver });
    const bench = b.step("bench", "Measure states, transitions and bytes as JSON Lines");
    const measure = b.addRunArtifact(producer);
    measure.addArg("--measure");
    bench.dependOn(&measure.step);
    const inventory = b.addRunArtifact(producer);
    inventory.addArg("--measure");
    inventory.expectStdOutEqual(@embedFile("test/fixtures/boolean-v1.jsonl"));
    lineage.dependOn(&inventory.step);
    const produce = b.addRunArtifact(producer);
    produce.has_side_effects = true;
    const saved = Input.output(produce, "snapshot", null);
    protocol.dependOn(demo);

    const bench_context = b.step("bench-context", "Measure issued classifier plans and detached updates");
    const late_measure = b.createModule(.{ .root_source_file = b.path("apps/bench_context.zig"), .target = target, .optimize = optimize });
    late_measure.addImport("praxis", lib);
    const measure_context = b.addExecutable(.{ .name = "praxis-bench-context", .root_module = late_measure });
    audit_step.dependOn(&measure_context.step);
    const samples = b.addRunArtifact(measure_context);
    samples.has_side_effects = true;
    bench_context.dependOn(&samples.step);

    const late_demo = b.step("demo-context", "Choose a classifier after recovering or joining independent streams");
    const late_driver = b.createModule(.{ .root_source_file = b.path("apps/late.zig"), .target = target, .optimize = optimize });
    late_driver.addImport("praxis", lib);
    const late_produce = b.addRunArtifact(b.addExecutable(.{ .name = "praxis-late", .root_module = late_driver }));
    late_produce.has_side_effects = true;
    const prefixes = Input.output(late_produce, "prefixes", null);
    audit_step.dependOn(late_demo);
    context.dependOn(late_demo);

    const chunk = b.createModule(.{ .root_source_file = b.path("apps/join.zig"), .target = target, .optimize = optimize });
    chunk.addImport("praxis", lib);
    const worker = b.addExecutable(.{ .name = "praxis-chunk", .root_module = chunk });
    const left = b.addRunArtifact(worker);
    const right = b.addRunArtifact(worker);
    left.has_side_effects = true;
    right.has_side_effects = true;
    left.addArg("a");
    right.addArg("b");
    const files = b.addWriteFiles();
    const chunks = [_]Input{
        Input.output(left, "left.cut", files),
        Input.output(right, "right.cut", files),
        Input.output(left, "runtime", files),
    };

    const wasm = b.step("wasm", "Build the standalone recovery programs for WASI");
    const test_wasm = b.step("test-wasm", "Replay the native fixtures with Wasmtime");
    const late_wasm = b.step("test-context-wasm", "Replay the late classifier with Wasmtime");
    test_wasm.dependOn(late_wasm);
    const wasi_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const Recovery = struct {
        name: []const u8,
        path: []const u8,
        inputs: []const Input,
        native_step: *Build.Step,
        wasi_step: *Build.Step,
    };
    const wasmtime = b.findProgramLazy(.{ .names = &.{"wasmtime"} });
    for ([_]Recovery{
        .{ .name = "praxis-recover", .path = "test/consumer/recover.zig", .inputs = &.{saved}, .native_step = demo, .wasi_step = test_wasm },
        .{ .name = "praxis-late-recover", .path = "test/consumer/late_recover.zig", .inputs = &.{prefixes}, .native_step = late_demo, .wasi_step = late_wasm },
        .{ .name = "praxis-join", .path = "test/consumer/join_recover.zig", .inputs = &chunks, .native_step = late_demo, .wasi_step = late_wasm },
    }) |fixture| {
        const native = b.createModule(.{ .root_source_file = b.path(fixture.path), .target = target, .optimize = optimize });
        const guest = b.createModule(.{ .root_source_file = b.path(fixture.path), .target = wasi_target, .optimize = .ReleaseSafe });
        for ([_]*Build.Module{ native, guest }) |isolated| {
            isolated.addImport("praxis_data", data);
            isolated.addImport("check", check);
            isolated.addImport("run", run);
        }
        const recover = b.addRunArtifact(b.addExecutable(.{ .name = fixture.name, .root_module = native }));
        for (fixture.inputs) |input| recover.addFileArg(input.file);
        fixture.native_step.dependOn(&recover.step);
        const wasi = b.addExecutable(.{ .name = fixture.name, .root_module = guest });
        const artifact = b.addInstallArtifact(wasi, .{});
        wasm.dependOn(&artifact.step);
        const replay = Build.Step.Run.create(b, "run wasmtime");
        replay.addFileArg2(wasmtime, .{ .make_absolute = true });
        replay.addArgs(&.{ "run", "--dir", "." });
        replay.setCwd(fixture.inputs[0].file.dirname());
        replay.addFileArg2(wasi.getEmittedBin(), .{ .make_absolute = true });
        for (fixture.inputs) |input| {
            replay.addFileInput(input.file);
            replay.addArg(input.name);
        }
        fixture.wasi_step.dependOn(&replay.step);
    }
    all.dependOn(audit_step);
    b.default_step.dependOn(audit_step);
}
