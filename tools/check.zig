const std = @import("std");
const mem = std.mem;
const io = std.testing.io;
const alloc = std.testing.allocator;
const Text = []const u8;

fn among(name: Text, list: []const Text) bool {
    for (list) |entry| if (mem.eql(u8, entry, name)) return true;
    return false;
}

fn allowed(path: Text, name: Text) bool {
    if (among(name, &.{ "std", "builtin" })) return true;
    if (mem.eql(u8, path, "tools/check.zig")) return mem.eql(u8, name, "suite_list");
    if (mem.eql(u8, path, "tools/fixture.zig") and mem.eql(u8, name, "test_paths")) return true;
    if (mem.startsWith(u8, path, "test/consumer/") and mem.endsWith(u8, path, "recover.zig"))
        return among(name, &.{ "praxis_data", "check", "run" });
    if (mem.endsWith(u8, name, ".zig") and mem.findAny(u8, name, "/\\") == null) return true;
    if (mem.startsWith(u8, path, "test/cases/")) return among(name, &.{ "praxis", "praxis_data", "oracle", "conventional" });
    if (mem.startsWith(u8, path, "test/consumer/")) return among(name, &.{ "praxis", "praxis_data", "check", "run" });
    if (mem.startsWith(u8, path, "apps/")) return mem.eql(u8, name, "praxis");
    if (mem.eql(u8, path, "src/praxis.zig")) return among(name, &.{ "praxis_data", "law", "language", "derive", "check", "simulation", "run", "host" });
    if (!mem.startsWith(u8, path, "src/")) return false;
    const layer = mem.sliceTo(path[4..], '/');
    if (mem.eql(u8, name, "praxis_data")) return among(layer, &.{ "law", "derive", "language", "check", "run", "host" });
    if (mem.eql(u8, name, "law")) return among(layer, &.{ "derive", "language", "check", "run" });
    if (mem.eql(u8, name, "check")) return among(layer, &.{ "run", "host" });
    return mem.eql(u8, layer, "host") and mem.eql(u8, name, "run");
}

fn imports(path: Text, source: [:0]const u8) !void {
    var tokens = std.zig.Tokenizer.init(source);
    while (true) {
        const token = tokens.next();
        switch (token.tag) {
            .eof => return,
            .invalid => return error.InvalidToken,
            .builtin => {},
            else => continue,
        }
        const builtin = source[token.loc.start..token.loc.end];
        if (mem.eql(u8, path, "tools/measure.zig") and mem.eql(u8, builtin, "@embedFile")) continue;
        if (among(builtin, &.{ "@cImport", "@embedFile" })) return error.ForbiddenBuiltin;
        if (!mem.eql(u8, builtin, "@import")) continue;
        if (tokens.next().tag != .l_paren) return error.InvalidImport;
        const arg = tokens.next();
        if (arg.tag != .string_literal) return error.InvalidImport;
        var closing = tokens.next().tag;
        if (closing == .comma) closing = tokens.next().tag;
        if (closing != .r_paren) return error.InvalidImport;
        const name = try std.zig.string_literal.parseAlloc(alloc, source[arg.loc.start..arg.loc.end]);
        defer alloc.free(name);
        if (!allowed(path, name)) return error.DisallowedDependency;
    }
}

test "complete imports keep their meaning across formatting and literal escapes" {
    const fails = std.testing.expectError;
    const oracle = "test/oracle/bits.zig";
    try fails(error.DisallowedDependency, imports("test/consumer/late_recover.zig", "@import(\"praxis\")"));
    try fails(error.DisallowedDependency, imports("test/consumer/recover.zig", "@import(\"main.zig\")"));
    const multiline = "@import(\n    \"praxis_data\",\n)";
    try fails(error.DisallowedDependency, imports(oracle, multiline));
    try imports("src/law/root.zig", multiline);
    try fails(error.DisallowedDependency, imports(oracle, "@import(\"std\"); @import(\"praxis\\x5fdata\")"));
    try fails(error.DisallowedDependency, imports(oracle, "@import(\"../cases/finite.zig\")"));
    try fails(error.InvalidImport, imports(oracle, "@import(name)"));
    try fails(error.ForbiddenBuiltin, imports(oracle, "@embedFile(\"fixture\")"));
    try fails(error.ForbiddenBuiltin, imports(oracle, "@cImport({})"));
    try imports(oracle, "// @import(\"praxis_data\")\nconst text = \"@embedFile\"; const s = @import(\"std\");");
}

test "every Zig source respects its layer and case files match registered suites" {
    const cwd = std.Io.Dir.cwd();
    const suites = @import("suite_list").suites;
    var seen: [suites.len]bool = @splat(false);
    for ([_]Text{ "test/oracle/bits.zig", "test/consumer/main.zig", "test/fixtures/boolean-v1.jsonl" }) |required| {
        if ((try cwd.statFile(io, required, .{})).size == 0) return error.EmptyFixture;
    }
    for ([_]Text{ "src", "test", "apps", "tools" }) |root| {
        var dir = try cwd.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(alloc);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory) {
                if (!among(entry.basename, &.{ ".zig-cache", "zig-out" })) try walker.enter(io, entry);
                continue;
            }
            if (!mem.endsWith(u8, entry.basename, ".zig")) {
                if (among(std.fs.path.extension(entry.basename), &.{ ".json", ".jsonl", ".zon" }) or
                    mem.eql(u8, entry.basename, ".DS_Store")) continue;
                std.debug.print("Unexpected source or fixture: {s}/{s}\n", .{ root, entry.path });
                return error.UnexpectedFile;
            }
            const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ root, entry.path });
            defer alloc.free(path);
            mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            errdefer std.debug.print("Checking {s}\n", .{path});
            if (mem.startsWith(u8, path, "test/cases/")) {
                var registered = false;
                for (suites, &seen) |suite, *found| {
                    if (!mem.eql(u8, path, suite)) continue;
                    found.* = true;
                    registered = true;
                }
                if (!registered) return error.UnregisteredSuite;
            }
            const source = try entry.dir.readFileAllocOptions(io, entry.basename, alloc, .unlimited, .of(u8), 0);
            defer alloc.free(source);
            try imports(path, source);
        }
    }
    for (suites, seen) |suite, found| {
        if (found) continue;
        std.debug.print("Missing {s}\n", .{suite});
        return error.MissingSuite;
    }
}
