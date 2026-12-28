const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ablate = b.option(bool, "ablate", "Disconnect converter transfers") orelse false;
    const dep = b.dependency("praxis", .{ .target = target, .optimize = optimize });
    const client = b.createModule(.{
        .root_source_file = b.path(if (ablate) "transfer_ablation.zig" else "main.zig"),
        .target = target,
        .optimize = optimize,
    });
    client.addImport("praxis", dep.module("praxis"));
    client.addImport("praxis_data", dep.module("praxis_data"));
    const test_step = b.step("test", "Exercise the public modules as a downstream package");
    if (ablate) {
        try disconnect(b, dep);
        const probe = b.addExecutable(.{ .name = "transfer-ablation", .root_module = client });
        const run = b.addRunArtifact(probe);
        run.has_side_effects = true;
        run.expectStdOutEqual("checked transfer\nchecked transfer\n");
        test_step.dependOn(&run.step);
    } else {
        const tests = b.addTest(.{ .root_module = client });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
}

fn disconnect(b: *std.Build, dep: *std.Build.Dependency) !void {
    const law = dep.module("praxis").import_table.get("law").?;
    const root = law.root_source_file.?;
    const arena = b.graph.arena;
    const path = try root.src_path.owner.root.joinString(arena, root.src_path.sub_path);
    b.dependOnFileContents(b.graph.cwdRelativePath(path));
    const source = try std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, arena, .unlimited);
    const transfer = "stack[n - 1] = (~x & m[0]) | (x & m[1]);";
    if (std.mem.count(u8, source, transfer) != 1) return error.ExpectedOneConverterTransfer;
    const at = std.mem.find(u8, source, transfer).?;
    const edited = b.fmt(
        "{s}if (op != disconnected) {s}\npub var disconnected: ?Op = null;\n",
        .{ source[0..at], source[at..] },
    );
    const copy = b.addWriteFiles();
    const name = std.fs.path.basename(path);
    _ = copy.addCopyDirectory(root.dirname(), ".", .{ .exclude_extensions = &.{name} });
    law.root_source_file = copy.add(name, edited);
}
