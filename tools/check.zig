const std = @import("std");
const mem = std.mem;
const io = std.testing.io;
const alloc = std.testing.allocator;
const Text = []const u8;
const identity = @import("environment.zig").identity;

fn among(name: Text, list: []const Text) bool {
    for (list) |entry| if (mem.eql(u8, entry, name)) return true;
    return false;
}

fn allowed(path: Text, name: Text) bool {
    if (among(name, &.{ "std", "builtin" })) return true;
    if (mem.eql(u8, path, "tools/check.zig")) {
        return among(name, &.{ "suite_list", "environment.zig" });
    }
    if (mem.eql(u8, path, "tools/fixture.zig") and mem.eql(u8, name, "test_paths")) return true;
    if (mem.startsWith(u8, path, "test/consumer/") and mem.endsWith(u8, path, "recover.zig"))
        return among(name, &.{ "praxis_data", "check", "run" });
    if (mem.eql(u8, path, "test/consumer/owner_driver.zig"))
        return among(name, &.{ "table_recover.zig", "host", "run" });
    if (mem.endsWith(u8, name, ".zig") and mem.findAny(u8, name, "/\\") == null) return true;
    if (mem.startsWith(u8, path, "test/cases/")) {
        return among(name, &.{ "praxis", "praxis_data", "oracle", "conventional" });
    }
    if (mem.startsWith(u8, path, "test/consumer/")) {
        return among(name, &.{ "praxis", "praxis_data", "check", "run" });
    }
    if (mem.startsWith(u8, path, "apps/")) return mem.eql(u8, name, "praxis");
    if (mem.eql(u8, path, "src/round.zig")) {
        return among(name, &.{ "praxis_data", "law", "derive", "check" });
    }
    if (mem.eql(u8, path, "src/praxis.zig")) {
        return among(name, &.{
            "praxis_data",
            "law",
            "language",
            "derive",
            "check",
            "simulation",
            "run",
            "host",
        });
    }
    if (!mem.startsWith(u8, path, "src/")) return false;
    const layer = mem.sliceTo(path[4..], '/');
    if (mem.eql(u8, name, "praxis_data")) {
        return among(layer, &.{ "law", "derive", "language", "check", "run", "host" });
    }
    if (mem.eql(u8, name, "law")) return among(layer, &.{ "derive", "language", "check", "run" });
    if (mem.eql(u8, name, "check")) return among(layer, &.{ "run", "host" });
    return mem.eql(u8, layer, "host") and mem.eql(u8, name, "run");
}

fn imports(path: Text, source: [:0]const u8) !void {
    var tokens = std.zig.Tokenizer.init(source);
    // Every non-EOF token consumes at least one byte of source.
    for (0..source.len + 1) |_| {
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
        const name = try std.zig.string_literal.parseAlloc(
            alloc,
            source[arg.loc.start..arg.loc.end],
        );
        defer alloc.free(name);
        if (!allowed(path, name)) return error.DisallowedDependency;
    }
    return error.InvalidToken;
}

test "complete imports keep their meaning across formatting and literal escapes" {
    const fails = std.testing.expectError;
    const oracle = "test/oracle/bits.zig";
    const owner = "test/consumer/owner_driver.zig";
    try fails(error.DisallowedDependency, imports(owner, "@import(\"praxis\")"));
    try fails(error.DisallowedDependency, imports(owner, "@import(\"main.zig\")"));
    try fails(
        error.DisallowedDependency,
        imports("test/consumer/table_recover.zig", "@import(\"host\")"),
    );
    try fails(
        error.DisallowedDependency,
        imports("test/consumer/late_recover.zig", "@import(\"praxis\")"),
    );
    try fails(
        error.DisallowedDependency,
        imports("test/consumer/recover.zig", "@import(\"main.zig\")"),
    );
    const multiline = "@import(\n    \"praxis_data\",\n)";
    try fails(error.DisallowedDependency, imports(oracle, multiline));
    try imports("src/law/root.zig", multiline);
    try fails(
        error.DisallowedDependency,
        imports(oracle, "@import(\"std\"); @import(\"praxis\\x5fdata\")"),
    );
    try fails(error.DisallowedDependency, imports(oracle, "@import(\"../cases/finite.zig\")"));
    try fails(error.InvalidImport, imports(oracle, "@import(name)"));
    try fails(error.ForbiddenBuiltin, imports(oracle, "@embedFile(\"fixture\")"));
    try fails(error.ForbiddenBuiltin, imports(oracle, "@cImport({})"));
    try imports(
        oracle,
        "// @import(\"praxis_data\")\nconst text = \"@embedFile\"; const s = @import(\"std\");",
    );
}

const layout = @import("suite_list");
const outputs = [_]Text{ layout.local, layout.global, layout.bin };

// Resolve both sides in the invocation directory. An install destination can
// appear while the audit runs, even if it was absent at build configuration.
fn output(parent: std.Io.Dir, name: Text) !bool {
    const actual = try identity(parent, name);
    for (outputs) |path| {
        const configured = identity(.cwd(), path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (mem.eql(u64, &actual, &configured)) return true;
    }
    return false;
}

// A source layer cannot become an opaque cache by passing its directory to --cache-dir.
fn checkOutput(parent: std.Io.Dir, name: Text) !void {
    const dest = try parent.openDir(io, name, .{ .iterate = true });
    defer dest.close(io);
    var it = dest.iterate();
    while (try it.next(io)) |child| {
        const extension = std.fs.path.extension(child.name);
        if (among(extension, &.{ ".zig", ".zon", ".json", ".jsonl" })) {
            return error.OutputOverlapsSource;
        }
    }
}

// A link on the way to an output (for example a prefix before bin exists)
// isn't a source file. Match the link itself within its physical parent.
// Never prune a real ancestor: its other children still need checking.
fn outputLink(dir: std.Io.Dir, name: Text) !bool {
    if ((try dir.statFile(io, name, .{})).kind != .directory) return false;
    const no_follow = std.Io.Dir.StatFileOptions{ .follow_symlinks = false };
    const link = try dir.statFile(io, name, no_follow);
    const cwd = std.Io.Dir.cwd();
    const parent = try identity(dir, ".");
    for (outputs) |path| {
        var component: ?Text = mem.trimEnd(u8, path, "/");
        while (component) |part| : (component = std.fs.path.dirname(part)) {
            const candidate = cwd.statFile(io, part, no_follow) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (candidate.kind != .sym_link or candidate.inode != link.inode) continue;
            const configured = try identity(cwd, std.fs.path.dirname(part) orelse ".");
            if (mem.eql(u64, &parent, &configured)) return true;
        }
    }
    return false;
}

fn checkImports(dir: std.Io.Dir, name: Text, path: Text) !void {
    // Match the pinned auditor's file bound. readFileAllocOptions excludes its limit.
    const file_bytes_max = 16 << 20;
    const limit = std.Io.Limit.limited(file_bytes_max + 1);
    const source = try dir.readFileAllocOptions(io, name, alloc, limit, .of(u8), 0);
    defer alloc.free(source);
    try imports(path, source);
}

test "every Zig source respects its layer and case files match registered suites" {
    const source_dir = try std.Io.Dir.cwd().openDir(io, layout.source, .{});
    defer source_dir.close(io);
    const suites = layout.suites;
    var seen: [suites.len]bool = @splat(false);
    if (try output(source_dir, ".")) return error.OutputOverlapsSource;
    const required_fixtures = [_]Text{
        "test/oracle/bits.zig",
        "test/consumer/main.zig",
        "test/fixtures/boolean-v1.jsonl",
    };
    for (required_fixtures) |required| {
        if ((try source_dir.statFile(io, required, .{})).size == 0) return error.EmptyFixture;
    }
    for ([_]Text{ "src", "test", "apps", "tools" }) |root| {
        if (try output(source_dir, root)) return error.OutputOverlapsSource;
        var dir = try source_dir.openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(alloc);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            const can_be_output = entry.kind == .directory or entry.kind == .sym_link;
            if (can_be_output and try output(entry.dir, entry.basename)) {
                try checkOutput(entry.dir, entry.basename);
                continue;
            }
            if (entry.kind == .sym_link) {
                if (try outputLink(entry.dir, entry.basename)) continue;
                std.debug.print("Unexpected source or fixture: {s}/{s}\n", .{ root, entry.path });
                return error.UnexpectedFile;
            }
            if (entry.kind == .directory) {
                if (!among(entry.basename, &.{ ".zig-cache", "zig-out" })) {
                    try walker.enter(io, entry);
                }
                continue;
            }
            if (!mem.endsWith(u8, entry.basename, ".zig")) {
                const extension = std.fs.path.extension(entry.basename);
                if (entry.kind == .file and entry.basename[0] == '.' and
                    among(extension, &.{ ".swp", ".swo", ".swn" })) continue;
                if (among(extension, &.{ ".json", ".jsonl", ".zon" }) or
                    (entry.kind == .file and among(entry.basename, &.{
                        ".DS_Store", ".gitignore", ".gitattributes",
                    }))) continue;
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
            try checkImports(entry.dir, entry.basename, path);
        }
    }
    for (suites, seen) |suite, found| {
        if (found) continue;
        std.debug.print("Missing {s}\n", .{suite});
        return error.MissingSuite;
    }
}
