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

fn hostModule(b: *Build, path: []const u8, optimize: std.lang.Optimize) *Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
}

fn addTooling(b: *Build, optimize: std.lang.Optimize) *Build.Step {
    const tools = b.step("tools", "Install the offline reference and measurement tools");
    const reference = b.addExecutable(.{
        .name = "praxis-reference",
        .root_module = hostModule(b, "tools/reference.zig", optimize),
    });
    const measure = b.addExecutable(.{
        .name = "praxis-measure",
        .root_module = hostModule(b, "tools/measure.zig", optimize),
    });
    for ([_]*Build.Step.Compile{ reference, measure }) |exe| {
        tools.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    const tests = b.step(
        "test-tools",
        "Check fixture provenance, isolated builds and benchmark answers",
    );
    const inventory = b.addRunArtifact(reference);
    inventory.has_side_effects = true;
    inventory.setCwd(b.path("."));
    tests.dependOn(&inventory.step);
    const driver = b.addExecutable(.{
        .name = "test-driver",
        .root_module = hostModule(b, "tools/driver.zig", optimize),
    });
    const paths = b.addOptions();
    paths.addOptionPathUntracked("source", b.path("."));
    paths.addOptionPathUntracked("scratch", Build.LazyPath.cache_root.path(b, "tmp"));
    paths.addOptionPath("measure", measure.getEmittedBin());
    paths.addOptionPath("driver", driver.getEmittedBin());
    const probe = hostModule(b, "tools/test.zig", optimize);
    probe.addOptions("test_paths", paths);
    const run = b.addRunArtifact(b.addTest(.{ .root_module = probe }));
    run.has_side_effects = true;
    // The generated paths and the caller's PATH share the invocation directory.
    tests.dependOn(&run.step);
    return tests;
}

const CoreModules = struct {
    data: *Build.Module,
    lib: *Build.Module,
    check: *Build.Module,
    run: *Build.Module,
    host: *Build.Module,
    conventional: *Build.Module,
    oracle: *Build.Module,
};

fn createModule(
    b: *Build,
    path: []const u8,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
    });
}

fn createCoreModules(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    visibility: enum { public, private },
) CoreModules {
    const data_options: Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/data/root.zig"),
        .target = target,
        .optimize = optimize,
    };
    const lib_options: Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/praxis.zig"),
        .target = target,
        .optimize = optimize,
    };
    const data = switch (visibility) {
        .public => b.addModule("praxis_data", data_options),
        .private => b.createModule(data_options),
    };
    const lib = switch (visibility) {
        .public => b.addModule("praxis", lib_options),
        .private => b.createModule(lib_options),
    };
    lib.addImport("praxis_data", data);
    const law = createModule(b, "src/law/root.zig", target, optimize);
    law.addImport("praxis_data", data);
    lib.addImport("law", law);
    const language = createModule(b, "src/language/root.zig", target, optimize);
    language.addImport("praxis_data", data);
    language.addImport("law", law);
    lib.addImport("language", language);
    const derive = createModule(b, "src/derive/root.zig", target, optimize);
    derive.addImport("praxis_data", data);
    derive.addImport("law", law);
    lib.addImport("derive", derive);
    const check = createModule(b, "src/check/root.zig", target, optimize);
    check.addImport("praxis_data", data);
    lib.addImport("check", check);
    const simulation = createModule(b, "src/check/boolean.zig", target, optimize);
    simulation.addImport("praxis_data", data);
    simulation.addImport("law", law);
    lib.addImport("simulation", simulation);
    const run = createModule(b, "src/run/root.zig", target, optimize);
    run.addImport("praxis_data", data);
    run.addImport("check", check);
    lib.addImport("run", run);
    const host = createModule(b, "src/host/root.zig", target, optimize);
    host.addImport("praxis_data", data);
    host.addImport("check", check);
    host.addImport("run", run);
    lib.addImport("host", host);
    return .{
        .data = data,
        .lib = lib,
        .check = check,
        .run = run,
        .host = host,
        .conventional = createModule(b, "test/conventional/root.zig", target, optimize),
        .oracle = createModule(b, "test/oracle/bits.zig", target, optimize),
    };
}

const SuiteSteps = struct {
    all: *Build.Step,
    audit_step: *Build.Step,
    audit_root: *Build.Module,
    lineage: *Build.Step,
    protocol: *Build.Step,
    context: *Build.Step,
};

const AuditSetup = struct {
    step: *Build.Step,
    root: *Build.Module,
    run: *Build.Step.Run,
    outputs: [3]Build.LazyPath,
};

fn addAuditStep(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
) AuditSetup {
    const audit_step = b.step("check", "Check formatting, imports, inventory and downstream use");
    const outputs = [_]Build.LazyPath{
        Build.LazyPath.cache_root,
        b.graph.path(.global_cache, ""),
        b.graph.path(.install_bin, ""),
    };
    const fmt = b.addFmt(.{
        .paths = &.{
            b.path("src"),
            b.path("apps"),
            b.path("test"),
            b.path("tools"),
            b.path("build.zig"),
            b.path("build.zig.zon"),
        },
        .exclude_paths = &outputs,
        .check = true,
    });
    audit_step.dependOn(&fmt.step);
    const audit_root = hostModule(b, "tools/check.zig", optimize);
    const audit = b.addRunArtifact(b.addTest(.{ .root_module = audit_root }));
    audit.has_side_effects = true;
    audit_step.dependOn(&audit.step);
    const consumer = createModule(b, "test/consumer/main.zig", target, optimize);
    consumer.addImport("praxis", mods.lib);
    consumer.addImport("praxis_data", mods.data);
    runTests(b, audit_step, consumer);
    const tiger_runner = createModule(b, "tools/tiger_style.zig", b.graph.host, optimize);
    const tiger_tests = b.addRunArtifact(b.addTest(.{ .root_module = tiger_runner }));
    tiger_tests.has_side_effects = true;
    audit_step.dependOn(&tiger_tests.step);
    const tiger_exe = b.addExecutable(.{ .name = "tiger-style", .root_module = tiger_runner });
    const tiger_run = b.addRunArtifact(tiger_exe);
    tiger_run.addArg("--build");
    tiger_run.addDirectoryArg2(b.path("."), .{ .make_absolute = true });
    tiger_run.addDirectoryArg2(.cache_root, .{ .make_absolute = true });
    tiger_run.has_side_effects = true;
    tiger_run.addArgs(&.{ "audit", "--head", "HEAD" });
    tiger_run.addPassthruArgs();
    b.step("tiger-style", "Audit committed Zig sources with the pinned TigerStyle auditor")
        .dependOn(&tiger_run.step);
    return .{ .step = audit_step, .root = audit_root, .run = audit, .outputs = outputs };
}

fn compareDetached(
    b: *Build,
    verifier: *Build.Step.Compile,
    suite: []const u8,
) *Build.Step.Run {
    const comparison = b.addRunArtifact(verifier);
    comparison.color = .disable;
    comparison.addArg(suite);
    return comparison;
}

const Detached = struct { verifier: *Build.Step.Compile, runner: *Build.Step.Compile };

fn addDetachedTests(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    boundary: *Build.Step,
    protocol: *Build.Step,
) Detached {
    const host = b.graph.host;
    const detached = createModule(b, "test/consumer/table_recover.zig", host, optimize);
    detached.addImport("praxis_data", mods.data);
    detached.addImport("check", mods.check);
    detached.addImport("run", mods.run);
    const runner = b.addExecutable(.{ .name = "praxis-table-run", .root_module = detached });

    const amendments = b.step(
        "test-amendments",
        "Compare independent amendment programs after producer exit",
    );
    const issue = createModule(b, "apps/amendments.zig", host, optimize);
    issue.addImport("praxis", mods.lib);
    const edit_control = "test/conventional/amendments.zig";
    runTests(b, amendments, createModule(b, edit_control, target, optimize));
    const verifier = b.addExecutable(.{
        .name = "verify-detached",
        .root_module = hostModule(b, "tools/detached.zig", optimize),
    });
    const verify_edits = compareDetached(b, verifier, "amendments");
    verify_edits.addArtifactArg(b.addExecutable(.{
        .name = "praxis-amend-issue",
        .root_module = issue,
    }));
    verify_edits.addArtifactArg(b.addExecutable(.{
        .name = "praxis-amend-control",
        .root_module = createModule(b, edit_control, host, optimize),
    }));
    verify_edits.addArtifactArg(runner);
    amendments.dependOn(&verify_edits.step);
    boundary.dependOn(amendments);

    const source = createModule(b, "apps/protocol.zig", host, optimize);
    source.addImport("praxis", mods.lib);
    const history_control = "test/conventional/protocol.zig";
    runTests(b, protocol, createModule(b, history_control, target, optimize));
    const verify_protocol = compareDetached(b, verifier, "protocol");
    verify_protocol.addArtifactArg(b.addExecutable(.{
        .name = "praxis-protocol-issue",
        .root_module = source,
    }));
    verify_protocol.addArtifactArg(b.addExecutable(.{
        .name = "praxis-protocol-control",
        .root_module = createModule(b, history_control, host, optimize),
    }));
    verify_protocol.addArtifactArg(runner);
    const owner = createModule(b, "test/consumer/owner_driver.zig", host, optimize);
    owner.addImport("praxis_data", mods.data);
    owner.addImport("check", mods.check);
    owner.addImport("run", mods.run);
    owner.addImport("host", mods.host);
    verify_protocol.addArtifactArg(b.addExecutable(.{
        .name = "praxis-owner",
        .root_module = owner,
    }));
    verify_protocol.addFileArg(b.path("test/fixtures/source-v1.json"));
    protocol.dependOn(&verify_protocol.step);
    return .{ .verifier = verifier, .runner = runner };
}

fn addQuestionTests(
    b: *Build,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    verifier: *Build.Step.Compile,
) *Build.Step {
    const step = b.step("test-questions", "Compare exact decoders and support after issuer exit");
    const host = b.graph.host;
    const source = createModule(b, "apps/questions.zig", host, optimize);
    source.addImport("praxis", mods.lib);
    const conventional = createModule(b, "test/conventional/questions.zig", host, optimize);
    const recover = createModule(b, "test/consumer/questions_recover.zig", host, optimize);
    recover.addImport("check", mods.check);
    recover.addImport("run", mods.run);
    const verify = compareDetached(b, verifier, "questions");
    verify.addArtifactArg(b.addExecutable(.{
        .name = "praxis-question-issue",
        .root_module = source,
    }));
    verify.addArtifactArg(b.addExecutable(.{
        .name = "praxis-question-control",
        .root_module = conventional,
    }));
    verify.addArtifactArg(b.addExecutable(.{
        .name = "praxis-question-run",
        .root_module = recover,
    }));
    step.dependOn(&verify.step);
    return step;
}

fn addScopeTests(
    b: *Build,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    detached: Detached,
) *Build.Step {
    const scope = b.step("test-scope", "Compare every scoped installation after producer exit");
    const source = createModule(b, "apps/scope.zig", b.graph.host, optimize);
    source.addImport("praxis", mods.lib);
    const control = createModule(b, "test/conventional/scope.zig", b.graph.host, optimize);
    const compare = compareDetached(b, detached.verifier, "scope");
    compare.addArtifactArg(b.addExecutable(.{
        .name = "praxis-scope-issue",
        .root_module = source,
    }));
    compare.addArtifactArg(b.addExecutable(.{
        .name = "praxis-scope-control",
        .root_module = control,
    }));
    compare.addArtifactArg(detached.runner);
    scope.dependOn(&compare.step);
    return scope;
}

fn addRoundTests(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    verifier: *Build.Step.Compile,
) *Build.Step {
    const round = b.step("test-round", "Compare local private commitments after producer exit");
    const joint = createModule(b, "apps/round.zig", b.graph.host, optimize);
    joint.addImport("praxis", mods.lib);
    const control = "test/conventional/round.zig";
    runTests(b, round, createModule(b, control, target, optimize));
    const actor = createModule(b, "test/consumer/round_recover.zig", b.graph.host, optimize);
    actor.addImport("check", mods.check);
    actor.addImport("run", mods.run);
    const verify_round = compareDetached(b, verifier, "round");
    verify_round.addArtifactArg(b.addExecutable(.{
        .name = "praxis-round-issue",
        .root_module = joint,
    }));
    verify_round.addArtifactArg(b.addExecutable(.{
        .name = "praxis-round-control",
        .root_module = createModule(b, control, b.graph.host, optimize),
    }));
    verify_round.addArtifactArg(b.addExecutable(.{
        .name = "praxis-round-actor",
        .root_module = actor,
    }));
    round.dependOn(&verify_round.step);
    return round;
}

fn addTestSuites(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
) SuiteSteps {
    const audit = addAuditStep(b, target, optimize, mods);
    const all = b.step("test", "Run deterministic offline tests");
    all.dependOn(addTooling(b, optimize));
    all.dependOn(&audit.run.step);
    const kernel = b.step("test-kernel", "Check finite completion");
    const boundary = b.step("test-boundary", "Check open terms and decoders");
    const lineage = b.step("test-lineage", "Check replay and state histories");
    for ([_]*Build.Step{ kernel, boundary, lineage }) |s| all.dependOn(s);
    const reference = b.step("test-oracle", "Run the literal source semantics in isolation");
    runTests(b, reference, mods.oracle);
    for ([_]*Build.Step{ kernel, boundary, lineage }) |s| s.dependOn(reference);
    const context = b.step("test-context", "Check finite witnesses for retained context");
    context.dependOn(reference);
    const guest = createModule(b, "src/run/guest.zig", target, optimize);
    guest.addImport("praxis_data", mods.data);
    guest.addImport("check", mods.check);
    runTests(b, context, guest);
    const fixture_test = b.addTest(.{
        .root_module = createModule(b, "apps/fixture.zig", target, optimize),
    });
    const publication = b.addRunArtifact(fixture_test);
    // std.testing.tmpDir creates its scratch directory relative to the process.
    publication.setCwd(.cache_root);
    context.dependOn(&publication.step);
    all.dependOn(context);
    const strategy = b.step("test-strategy", "Check decentralized strategies and probes");
    const stream = b.step("test-stream", "Check delayed interpretation and change of handler");
    const protocol = b.step("test-protocol", "Check serialized runtime against source histories");
    runTests(b, lineage, mods.conventional);
    const local = if (target.query.isNative())
        mods
    else
        createCoreModules(b, b.graph.host, optimize, .private);
    const detached = addDetachedTests(b, target, optimize, local, boundary, protocol);
    kernel.dependOn(protocol);
    lineage.dependOn(protocol);
    boundary.dependOn(addQuestionTests(b, optimize, local, detached.verifier));
    lineage.dependOn(addScopeTests(b, optimize, local, detached));
    strategy.dependOn(addRoundTests(b, target, optimize, local, detached.verifier));
    all.dependOn(strategy);
    all.dependOn(stream);
    registerCaseSuites(b, target, optimize, mods, audit, .{
        kernel, boundary, strategy, stream, protocol, lineage, context,
    });
    return .{
        .all = all,
        .audit_step = audit.step,
        .audit_root = audit.root,
        .lineage = lineage,
        .protocol = protocol,
        .context = context,
    };
}

const Suite = struct { *Build.Step, []const u8 };

const context_cases = [_][]const u8{
    "context_late",
    "context_issue",
    "context_stream",
    "context_round",
    "context_join",
    "context_action",
    "context_support",
    "context_refinement",
    "context_choice",
    "context_coordination",
    "context_routes",
    "context_word",
    "context_natural",
    "context_limbs",
    "context_limb_sequences",
    "context_offers",
    "context_pending",
    "context_retention",
    "context_calls",
    "context_admission",
    "context_requests",
    "context_replies",
    "context_cycles",
    "context_handlers",
    "context_effects",
    "context_trials",
    "context_forks",
    "context_successors",
    "context_computed",
    "context_trial_routes",
    "context_trial_cut",
    "context_cursor_sequences",
    "context_return",
    "context_shallow",
    "context_byte",
    "context_linear",
    "context_nested",
    "context_names",
    "context_resident",
    "context_records",
    "context_record_capture",
    "context_returns",
    "context_joint",
    "context_periodic",
    "context_periodic_check",
    "context_periodic_limits",
    "context_variations",
    "context_counter",
    "context_control",
};

fn registerCaseSuites(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    audit: AuditSetup,
    groups: [7]*Build.Step,
) void {
    const kernel, const boundary, const strategy, const stream = groups[0..4].*;
    const protocol, const lineage, const context = groups[4..].*;
    var context_suites: [context_cases.len]Suite = undefined;
    for (&context_suites, context_cases) |*suite, name| suite.* = .{ context, name };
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
        .{ lineage, "source" },
    } ++ context_suites;
    var paths: [suites.len][]const u8 = undefined;
    for (suites, &paths) |suite, *registered| {
        const path = b.fmt("test/cases/{s}.zig", .{suite[1]});
        registered.* = path;
        registerCase(b, target, optimize, mods, suite[0], path);
    }
    registerInventory(b, audit, &paths);
}

fn registerInventory(b: *Build, audit: AuditSetup, paths: []const []const u8) void {
    const suite_list = b.addOptions();
    suite_list.addOption([]const []const u8, "suites", paths);
    suite_list.addOptionPathUntracked("source", b.path("."));
    for (audit.outputs, [_][]const u8{ "local", "global", "bin" }) |output, name| {
        suite_list.addOptionPathUntracked(name, output);
    }
    audit.root.addOptions("suite_list", suite_list);
}

fn registerCase(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    group: *Build.Step,
    path: []const u8,
) void {
    const root = b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("praxis", mods.lib);
    root.addImport("oracle", mods.oracle);
    root.addImport("conventional", mods.conventional);
    root.addImport("praxis_data", mods.data);
    runTests(b, group, root);
}

// The host may receive an absolute cache path. The guest sees only the
// file name inside the preopened directory, regardless of the cache root.
const Input = struct {
    file: Build.LazyPath,
    name: []const u8,

    fn output(run: *Build.Step.Run, name: []const u8, group: ?*Build.Step.WriteFile) Input {
        const file = run.addOutputFileArg2(name, .{});
        return .{
            .file = if (group) |dir| dir.addCopyFile(file, name) else file,
            .name = name,
        };
    }
};

fn suffixInput(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
) Input {
    const module = createModule(b, "test/consumer/suffix_issue.zig", target, optimize);
    module.addImport("praxis", mods.lib);
    const issue = b.addRunArtifact(
        b.addExecutable(.{ .name = "praxis-suffix-issue", .root_module = module }),
    );
    issue.has_side_effects = true;
    return Input.output(issue, "suffix", null);
}

fn addJoinChunks(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
) [3]Input {
    const chunk = createModule(b, "apps/join.zig", target, optimize);
    chunk.addImport("praxis", mods.lib);
    const worker = b.addExecutable(.{ .name = "praxis-chunk", .root_module = chunk });
    const left = b.addRunArtifact(worker);
    const right = b.addRunArtifact(worker);
    left.has_side_effects = true;
    right.has_side_effects = true;
    left.addArg("a");
    right.addArg("b");
    const files = b.addWriteFiles();
    return .{
        Input.output(left, "left.cut", files),
        Input.output(right, "right.cut", files),
        Input.output(left, "runtime", files),
    };
}

fn addDemosAndWasm(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    steps: SuiteSteps,
) void {
    const demo = b.step("demo", "Compile a fresh open program and continue in an isolated process");
    const driver = createModule(b, "apps/demo.zig", target, optimize);
    driver.addImport("praxis", mods.lib);
    const producer = b.addExecutable(.{ .name = "praxis-demo", .root_module = driver });
    const bench = b.step("bench", "Measure states, transitions and bytes as JSON Lines");
    const measure = b.addRunArtifact(producer);
    measure.addArg("--measure");
    bench.dependOn(&measure.step);
    const inventory = b.addRunArtifact(producer);
    inventory.addArg("--measure");
    inventory.expectStdOutEqual(@embedFile("test/fixtures/boolean-v1.jsonl"));
    steps.lineage.dependOn(&inventory.step);
    const produce = b.addRunArtifact(producer);
    produce.has_side_effects = true;
    const saved = Input.output(produce, "snapshot", null);
    steps.protocol.dependOn(demo);

    const bench_context = b.step(
        "bench-context",
        "Measure issued classifier plans and detached updates",
    );
    const late_measure = createModule(b, "apps/bench_context.zig", target, optimize);
    late_measure.addImport("praxis", mods.lib);
    const measure_context = b.addExecutable(.{
        .name = "praxis-bench-context",
        .root_module = late_measure,
    });
    steps.audit_step.dependOn(&measure_context.step);
    const samples = b.addRunArtifact(measure_context);
    samples.has_side_effects = true;
    bench_context.dependOn(&samples.step);

    const late_demo = b.step(
        "demo-context",
        "Recover classifier streams, a guest and a captured trial",
    );
    const late_produce = producerRun(b, target, optimize, mods, "praxis-late", "apps/late.zig");
    const prefixes = Input.output(late_produce, "prefixes", null);
    steps.audit_step.dependOn(late_demo);
    steps.context.dependOn(late_demo);

    const chunks = addJoinChunks(b, target, optimize, mods);
    addWasmRecovery(b, target, optimize, mods, demo, late_demo, saved, prefixes, &chunks);
}

const RecoveryFixture = struct {
    name: []const u8,
    path: []const u8,
    inputs: []const Input,
    native_step: *Build.Step,
    wasi_step: *Build.Step,
    phases: []const ?Phase = &.{null},
    control_inputs: ?[]const u8 = null,

    const Phase = struct {
        name: ?[]const u8 = null,
        expected: []const u8,
    };
};

fn addRecoveryFixture(
    b: *Build,
    target: Build.ResolvedTarget,
    wasi_target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    wasm: *Build.Step,
    wasmtime: Build.LazyPath,
    fixture: RecoveryFixture,
) void {
    const native = createModule(b, fixture.path, target, optimize);
    const guest = createModule(b, fixture.path, wasi_target, .ReleaseSafe);
    for ([_]*Build.Module{ native, guest }) |isolated| {
        if (fixture.control_inputs != null) continue;
        isolated.addImport("praxis_data", mods.data);
        isolated.addImport("check", mods.check);
        isolated.addImport("run", mods.run);
    }
    const local = b.addExecutable(.{ .name = fixture.name, .root_module = native });
    const wasi = b.addExecutable(.{ .name = fixture.name, .root_module = guest });
    const artifact = b.addInstallArtifact(wasi, .{});
    wasm.dependOn(&artifact.step);
    var previous: ?[2]*Build.Step = null;
    for (fixture.phases) |phase| {
        const recover = b.addRunArtifact(local);
        const replay = Build.Step.Run.create(b, "run wasmtime");
        replay.addFileArg2(wasmtime, .{ .make_absolute = true });
        replay.addArgs(&.{ "run", "--dir", "." });
        replay.setCwd(fixture.inputs[0].file.dirname());
        replay.addFileArg2(wasi.getEmittedBin(), .{ .make_absolute = true });
        for (fixture.inputs) |input| {
            recover.addFileArg(input.file);
            replay.addFileInput(input.file);
            replay.addArg(input.name);
        }
        for ([_]*Build.Step.Run{ recover, replay }, 0..) |run, i| {
            if (previous) |prior| run.step.dependOn(prior[i]);
            if (fixture.control_inputs) |authored| run.addArg(authored);
            if (phase) |part| {
                run.has_side_effects = true;
                if (part.name) |name| run.addArg(name);
                run.expectStdOutEqual(part.expected);
            }
        }
        previous = .{ &recover.step, &replay.step };
    }
    fixture.native_step.dependOn(previous.?[0]);
    fixture.wasi_step.dependOn(previous.?[1]);
}

fn producerRun(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    name: []const u8,
    path: []const u8,
) *Build.Step.Run {
    const issue = createModule(b, path, target, optimize);
    issue.addImport("praxis", mods.lib);
    const run = b.addRunArtifact(b.addExecutable(.{ .name = name, .root_module = issue }));
    run.has_side_effects = true;
    return run;
}

fn namesFixtures(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    native: *Build.Step,
    wasi: *Build.Step,
) [2]RecoveryFixture {
    const issuer = createModule(b, "test/cases/context_names.zig", target, optimize);
    issuer.addImport("praxis", mods.lib);
    issuer.addImport("oracle", mods.oracle);
    issuer.addImport("conventional", mods.conventional);
    const issue = b.addRunArtifact(
        b.addExecutable(.{ .name = "praxis-names-issue", .root_module = issuer }),
    );
    issue.has_side_effects = true;
    const oracle = @import("test/oracle/names.zig");
    const authored = std.json.Stringify.valueAlloc(b.allocator, .{
        .atoms = oracle.atoms,
        .occurrence = 37,
    }, .{}) catch @panic("E2 input allocation failed");
    const control = createModule(b, "test/conventional/names_issue.zig", target, optimize);
    const save = b.addRunArtifact(
        b.addExecutable(.{ .name = "praxis-control-issue", .root_module = control }),
    );
    save.has_side_effects = true;
    save.addArg(authored);
    const inputs = b.graph.alloc(Input, 2);
    inputs[0] = Input.output(issue, "names", null);
    inputs[1] = Input.output(save, "frames", null);
    const expected = oracle.transcript(b.allocator) catch |err| {
        std.debug.panic("E2 expected transcript failed with {s}", .{@errorName(err)});
    };
    const phases = b.graph.alloc(?RecoveryFixture.Phase, 1);
    phases[0] = .{ .expected = expected };
    return .{
        .{
            .name = "praxis-names-recover",
            .path = "test/consumer/names_recover.zig",
            .inputs = inputs[0..1],
            .native_step = native,
            .wasi_step = wasi,
            .phases = phases,
        },
        .{
            .name = "praxis-control-recover",
            .path = "test/conventional/names_recover.zig",
            .inputs = inputs[1..],
            .native_step = native,
            .wasi_step = wasi,
            .phases = phases,
            .control_inputs = authored,
        },
    };
}

fn guestFixture(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    steps: [2]*Build.Step,
    comptime name: []const u8,
    comptime program: []const u8,
    comptime expected: []const u8,
) RecoveryFixture {
    const path = "test/cases/context_" ++ program ++ ".zig";
    const issue = producerRun(b, target, optimize, mods, "praxis-" ++ name ++ "-issue", path);
    const inputs = b.graph.alloc(Input, 1);
    inputs[0] = Input.output(issue, name, null);
    return .{
        .name = "praxis-" ++ name ++ "-recover",
        .path = "test/consumer/" ++ name ++ "_recover.zig",
        .inputs = inputs,
        .phases = &.{.{ .expected = expected }},
        .native_step = steps[0],
        .wasi_step = steps[1],
    };
}

fn replayCase(
    name: []const u8,
    path: []const u8,
    inputs: []const Input,
    steps: [2]*Build.Step,
) RecoveryFixture {
    return .{
        .name = name,
        .path = path,
        .inputs = inputs,
        .native_step = steps[0],
        .wasi_step = steps[1],
    };
}

fn addWasmRecovery(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    mods: CoreModules,
    demo: *Build.Step,
    late_demo: *Build.Step,
    saved: Input,
    prefixes: Input,
    chunks: []const Input,
) void {
    const wasm = b.step("wasm", "Build the standalone recovery programs for WASI");
    const test_wasm = b.step("test-wasm", "Replay the native fixtures with Wasmtime");
    const late_wasm = b.step("test-context-wasm", "Replay classifiers and guests in WASI");
    test_wasm.dependOn(late_wasm);
    const wasi_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wasmtime = b.findProgramLazy(.{ .names = &.{"wasmtime"} });
    const guest = producerRun(b, target, optimize, mods, "praxis-guest-issue", "apps/guest.zig");
    const routes = "test/cases/context_trial_routes.zig";
    const capture = producerRun(b, target, optimize, mods, "praxis-trial-issue", routes);
    const oracle = @import("test/oracle/trial.zig");
    const names = namesFixtures(b, target, optimize, mods, late_demo, late_wasm);
    const steps = [2]*Build.Step{ late_demo, late_wasm };
    const fixtures = names ++ [_]RecoveryFixture{
        guestFixture(b, target, optimize, mods, steps, "periodic", "pending", &.{ 0, 0, 1, 1 }),
        guestFixture(b, target, optimize, mods, steps, "cursor", "trial_cut", &.{1}),
        replayCase("praxis-recover", "test/consumer/recover.zig", &.{saved}, .{ demo, test_wasm }),
        replayCase(
            "praxis-suffix-recover",
            "test/consumer/suffix_recover.zig",
            &.{suffixInput(b, target, optimize, mods)},
            steps,
        ),
        replayCase("praxis-late-recover", "test/consumer/late_recover.zig", &.{prefixes}, steps),
        replayCase("praxis-join", "test/consumer/join_recover.zig", chunks, steps),
        replayCase(
            "praxis-guest-recover",
            "test/consumer/guest_recover.zig",
            &.{Input.output(guest, "guest.runtime", null)},
            steps,
        ),
        .{
            .name = "praxis-open-recover",
            .path = "test/consumer/open_recover.zig",
            .inputs = &.{Input.output(capture, "trial", null)},
            .phases = &.{
                .{ .name = "initial", .expected = &oracle.transcript(false) },
                .{ .name = "resume", .expected = &oracle.transcript(true) },
            },
            .native_step = late_demo,
            .wasi_step = late_wasm,
        },
    };
    for (fixtures) |fixture| {
        addRecoveryFixture(b, target, wasi_target, optimize, mods, wasm, wasmtime, fixture);
    }
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mods = createCoreModules(b, target, optimize, .public);
    const steps = addTestSuites(b, target, optimize, mods);
    addDemosAndWasm(b, target, optimize, mods, steps);
    steps.all.dependOn(steps.audit_step);
    b.default_step.dependOn(steps.audit_step);
}
