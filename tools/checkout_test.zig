const std = @import("std");
const audit = @import("audit_process.zig").verifier;
const measure = @import("measure_process.zig").verifier;
const reference = @import("reference_process.zig").verifier;
const verify = checkout.verify;
const checkout = @import("checkout.zig");
const Repo = @import("fixture.zig");
const io = std.testing.io;
const equal = std.testing.expectEqualStrings;
const fails = std.testing.expectError;
const Text = []const u8;

fn write(dir: std.Io.Dir, name: Text, bytes: Text) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
}

fn check(repo: *const Repo) !checkout.Source {
    return verify(repo.arena, io, &repo.env, repo.cwd, &.{"input"}, reference, .caller);
}

fn checkAuditor(repo: *const Repo) !checkout.Source {
    return verify(repo.arena, io, &repo.env, repo.cwd, &.{}, audit, .{ .isolated = repo.root });
}

test "the snapshot, index and literal worktree all agree with the reported commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    var repo = try Repo.init(alloc, tmp.dir);
    const dir = repo.dir;
    defer dir.close(io);

    try write(dir, "input", "original");
    try write(dir, "empty", "");
    try write(dir, ".gitignore", "out/\n");
    try dir.createDirPath(io, "src");
    try write(dir, "src/main.zig", "const dep = @import(\"local.zig\");");
    const raw = "src/λ\tline\n\"quoted\".zig";
    try write(dir, raw, "literal");
    try dir.createDirPath(io, ".git/info");
    try write(dir, ".git/info/exclude", "src/local.zig\n");
    try write(dir, "src/local.zig", "pub const local = true;");
    try repo.git(&.{ "add", "input", "empty", ".gitignore", "src/main.zig", raw });
    try repo.commit();

    const expected = checkout.Source{
        .commit = try repo.read(&.{ "rev-parse", "HEAD" }),
        .tree = try repo.read(&.{ "rev-parse", "HEAD^{tree}" }),
    };
    const required = &.{ "input", raw };
    try fails(error.FileNotFound, verify(alloc, io, &repo.env, "", required, reference, .caller));
    const bad = try std.fmt.allocPrint(alloc, "{s}/input/..", .{repo.cwd});
    try fails(error.NotDir, verify(alloc, io, &repo.env, bad, required, reference, .caller));
    try tmp.dir.symLink(io, "work:sample/src", "via", .{ .is_directory = true });
    const via = try std.fmt.allocPrint(alloc, "{s}/via/..", .{repo.root});
    const via_source = try verify(alloc, io, &repo.env, via, required, reference, .caller);
    try std.testing.expectEqualDeep(expected, via_source);

    try dir.createDirPath(io, "src/empty-dir");
    try dir.createDirPath(io, "out/snapshot");
    const nested = try dir.realPathFileAlloc(io, "out", alloc);
    const snapshot = try dir.realPathFileAlloc(io, "out/snapshot", alloc);
    const child = verify(alloc, io, &repo.env, nested, required, reference, .caller);
    try fails(error.NotCheckoutRoot, child);
    try fails(
        error.UntrackedInput,
        verify(alloc, io, &repo.env, repo.cwd, &.{"src/local.zig"}, reference, .caller),
    );
    const source = try verify(alloc, io, &repo.env, repo.cwd, required, measure, .{ .measure = .{
        .scratch = repo.root,
        .snapshot = snapshot,
    } });
    try std.testing.expectEqualDeep(expected, source);
    try equal("literal", try dir.readFileAlloc(io, "out/snapshot/" ++ raw, alloc, .unlimited));
    try equal(
        try dir.readFileAlloc(io, "src/main.zig", alloc, .unlimited),
        try dir.readFileAlloc(io, "out/snapshot/src/main.zig", alloc, .unlimited),
    );
    try fails(error.FileNotFound, dir.access(io, "out/snapshot/src/local.zig", .{}));
    try fails(error.FileNotFound, dir.access(io, "out/snapshot/src/empty-dir", .{}));
    try fails(error.FileNotFound, dir.access(io, "out/snapshot/out", .{}));

    try checkIndex(&repo);
    try checkNames(&repo);

    try repo.git(&.{ "init", "-q", "--template=", "child" });
    try fails(error.DirtyCheckout, check(&repo));
    try dir.rename("child", dir, "out/child", io);
    try checkReferences(&repo, expected, required);
}

fn checkReferences(repo: *Repo, expected: checkout.Source, required: []const Text) !void {
    const dir = repo.dir;
    const alloc = repo.arena;

    // Supplying a peer and inheriting a peer from the caller must stay distinct.
    try repo.git(&.{ "worktree", "add", "-q", "--detach", "out/peer" });
    const peer = try dir.realPathFileAlloc(io, "out/peer", alloc);
    const peer_source = try verify(alloc, io, &repo.env, peer, required, reference, .caller);
    try std.testing.expectEqualDeep(expected, peer_source);
    try write(dir, "out/peer/input", "changed");
    try repo.env.put("GIT_WORK_TREE", peer);
    try std.testing.expectEqualDeep(expected, try check(repo));
    try fails(error.BlobMismatch, verify(alloc, io, &repo.env, peer, required, reference, .caller));
    _ = repo.env.swapRemove("GIT_WORK_TREE");

    // Restoring command configuration for ignores must not let a clean peer
    // hide a new untracked path in the selected checkout.
    try repo.env.put("GIT_CONFIG_COUNT", "1");
    try repo.env.put("GIT_CONFIG_KEY_0", "core.worktree");
    try repo.env.put("GIT_CONFIG_VALUE_0", peer);
    try write(dir, "untracked", "here");
    try fails(error.DirtyCheckout, check(repo));
    try dir.deleteFile(io, "untracked");
    try std.testing.expectEqualDeep(expected, try check(repo));
    _ = repo.env.swapRemove("GIT_CONFIG_COUNT");

    // A local replacement must not pair our commit with another tree.
    try repo.git(&.{ "rm", "-q", "empty" });
    try repo.commit();
    const actual = try repo.read(&.{ "rev-parse", "HEAD^{tree}" });
    try repo.git(&.{ "replace", "HEAD", "HEAD^" });
    try equal(expected.tree, try repo.read(&.{ "rev-parse", "HEAD^{tree}" }));
    try equal(actual, (try check(repo)).tree);
    try repo.git(&.{ "replace", "-d", "HEAD" });

    try repo.git(&.{ "-c", "tag.gpgSign=false", "tag", "raw-tree", "HEAD^{tree}" });
    try repo.git(&.{ "symbolic-ref", "HEAD", "refs/tags/raw-tree" });
    try fails(error.GitFailed, check(repo));
    const kind = checkout.Checkout{ .measure = .{ .scratch = repo.root } };
    try fails(error.GitFailed, verify(alloc, io, &repo.env, repo.cwd, required, measure, kind));
}

test "private setup and caller scans agree even with a system excludes file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    var repo = try Repo.init(alloc, tmp.dir);
    defer repo.dir.close(io);

    try write(tmp.dir, "system", "[core]\nexcludesFile = ~/excludes\n");
    try write(tmp.dir, "excludes", "*.zig\n");
    const system = try tmp.dir.realPathFileAlloc(io, "system", alloc);
    try repo.git_tool.env.put("GIT_CONFIG_SYSTEM", system);
    try repo.env.put("GIT_CONFIG_SYSTEM", system);
    try write(repo.dir, "input", "original");
    try write(repo.dir, "tracked.zig", "");
    try repo.git(&.{ "add", "input", "tracked.zig" });
    try repo.commit();
    const clean = try check(&repo);
    try write(repo.dir, "other.zig", "");
    try fails(error.DirtyCheckout, check(&repo));

    // An ordinary caller can choose to use the same system file.
    _ = repo.env.swapRemove("GIT_CONFIG_NOSYSTEM");
    try std.testing.expectEqualDeep(clean, try check(&repo));
    try fails(error.DirtyCheckout, checkAuditor(&repo));
}

test "only caller checkouts honor the selected global Git excludes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    var repo = try Repo.init(alloc, tmp.dir);
    defer repo.dir.close(io);
    try write(repo.dir, "input", "original");
    try repo.git(&.{ "add", "input" });
    try repo.commit();

    try write(tmp.dir, ".gitconfig", "[broken\n");
    try write(tmp.dir, "selected", "[core]\nexcludesFile = ~/excludes\n");
    try write(tmp.dir, "excludes", "build.o\ninput\n");
    try repo.env.put("GIT_CONFIG_GLOBAL", try tmp.dir.realPathFileAlloc(io, "selected", alloc));
    const clean = try checkAuditor(&repo);
    try write(repo.dir, "build.o", "output");
    try std.testing.expectEqualDeep(clean, try check(&repo));
    // Even without a gitconfig, Git normally reads the XDG ignore file.
    try repo.env.put("XDG_CONFIG_HOME", repo.root);
    try tmp.dir.createDirPath(io, "git");
    try write(tmp.dir, "git/ignore", "build.o\n");
    try fails(error.DirtyCheckout, checkAuditor(&repo));
    try write(repo.dir, "input", "changed");
    try fails(error.BlobMismatch, check(&repo));
    try write(repo.dir, "input", "original");
    try write(repo.dir, "extra", "untracked");
    try fails(error.DirtyCheckout, check(&repo));
}

test "command excludes can reveal an output ignored by the repository" {
    try checkCommandExcludes("local.o", false);
}

test "command excludes can ignore an output visible to the repository" {
    try checkCommandExcludes("caller.o", true);
}

fn checkCommandExcludes(output: Text, ignored: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    var repo = try Repo.init(alloc, tmp.dir);
    defer repo.dir.close(io);
    try write(repo.dir, "input", "original");
    try repo.git(&.{ "add", "input" });
    try repo.commit();
    try write(tmp.dir, "local", "local.o\n");
    try write(tmp.dir, "caller", "caller.o\n");
    try repo.git(&.{ "config", "core.excludesFile", "~/local" });
    const clean = try check(&repo);
    try write(repo.dir, output, "output");
    const others = &.{ "ls-files", "--others", "--exclude-standard" };
    try equal(if (ignored) output else "", try repo.read(others));

    // Give Git and both verifiers the same environment. Only the caller follows
    // the command override, whether supplied by numbered pairs or a parent git -c.
    const env = &repo.git_tool.env;
    try env.put("GIT_CONFIG_COUNT", "2");
    try env.put("GIT_CONFIG_KEY_0", "core.excludesFile");
    try env.put("GIT_CONFIG_VALUE_0", "~/local");
    try env.put("GIT_CONFIG_KEY_1", "core.excludesFile");
    try env.put("GIT_CONFIG_VALUE_1", "~/caller");
    for ([_]bool{ false, true }) |parameters| {
        if (parameters) {
            _ = env.swapRemove("GIT_CONFIG_COUNT");
            try env.put("GIT_CONFIG_PARAMETERS", "'core.excludesFile'='~/caller'");
        }
        try equal(if (ignored) "" else output, try repo.read(others));
        const auditor = verify(alloc, io, env, repo.cwd, &.{}, audit, .{ .isolated = repo.root });
        if (ignored) {
            try fails(error.DirtyCheckout, auditor);
        } else {
            try std.testing.expectEqualDeep(clean, try auditor);
        }
        const modes = [_]checkout.Checkout{ .caller, .{ .measure = .{ .scratch = repo.root } } };
        for (modes, [_]checkout.Runner{ reference, measure }) |mode, runner| {
            const caller = verify(alloc, io, env, repo.cwd, &.{"input"}, runner, mode);
            if (ignored) {
                try std.testing.expectEqualDeep(clean, try caller);
            } else {
                try fails(error.DirtyCheckout, caller);
            }
        }
    }
}

test "only auditor verification accepts the pinned VERSION link and its literal target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    const repo = try Repo.init(alloc, tmp.dir);
    const dir = repo.dir;
    defer dir.close(io);

    const link = "apps/seq/src/v1/VERSION";
    const target = "../../VERSION";
    try dir.createDirPath(io, "apps/seq/src/v1");
    try write(dir, "apps/seq/VERSION", "1\n");
    try repo.git(&.{ "add", "apps/seq/VERSION" });
    try repo.commit();
    _ = try checkAuditor(&repo);

    try dir.symLink(io, target, link, .{});
    try repo.git(&.{ "add", link });
    try repo.commit();
    const source = try checkAuditor(&repo);
    try equal(try repo.read(&.{ "rev-parse", "HEAD" }), source.commit);
    try fails(error.PathMismatch, verify(alloc, io, &repo.env, repo.cwd, &.{}, reference, .caller));

    try dir.deleteFile(io, link);
    try write(dir, link, target);
    try fails(error.PathMismatch, checkAuditor(&repo));
    try repo.git(&.{ "add", link });
    try fails(error.IndexMismatch, checkAuditor(&repo));
    try repo.git(&.{ "restore", "--staged", link });

    try dir.deleteFile(io, link);
    try dir.symLink(io, target ++ ".other", link, .{});
    try fails(error.BlobMismatch, checkAuditor(&repo));
    try repo.git(&.{ "add", link });
    try repo.commit();
    try fails(error.BlobMismatch, checkAuditor(&repo));
    try dir.deleteFile(io, link);
    try dir.symLink(io, target, link, .{});
    try fails(error.BlobMismatch, checkAuditor(&repo));

    try dir.symLink(io, target, "apps/seq/src/v1/extra", .{});
    try repo.git(&.{ "add", link, "apps/seq/src/v1/extra" });
    try repo.commit();
    try fails(error.PathMismatch, checkAuditor(&repo));
}

test "a local promisor cannot supply missing objects during verification" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var tmp = try Repo.tmpDir();
    defer tmp.cleanup();
    const repo = try Repo.init(arena.allocator(), tmp.dir);
    defer repo.dir.close(io);
    try write(repo.dir, "input", "original");
    try repo.git(&.{ "add", "input" });
    try repo.commit();

    try repo.git(&.{
        "clone", "--bare", "--local", "--no-hardlinks", "--template=", ".", "../mirror",
    });
    try repo.git(&.{ "-C", "../mirror", "config", "uploadpack.allowFilter", "true" });
    try repo.git(&.{ "config", "remote.origin.url", "../mirror" });
    try repo.git(&.{ "config", "remote.origin.promisor", "true" });
    try repo.git(&.{ "config", "protocol.file.allow", "always" });
    _ = try check(&repo);

    // Leave HEAD, index and files intact. Even peeling HEAD can fetch a pack.
    try repo.dir.rename(".git/objects", tmp.dir, "saved", io);
    try repo.dir.createDirPath(io, ".git/objects/pack");
    const count = &.{ "count-objects", "-v" };
    const before = try repo.read(count);
    try fails(error.GitFailed, check(&repo));
    try equal(before, try repo.read(count));
}

fn checkIndex(repo: *const Repo) !void {
    const dir = repo.dir;
    try repo.git(&.{ "config", "core.untrackedCache", "keep" });
    try repo.git(&.{ "update-index", "--untracked-cache" });
    try repo.git(&.{ "status", "--porcelain" });
    const before = try dir.readFileAlloc(io, ".git/index", repo.arena, .unlimited);
    try std.testing.expect(std.mem.find(u8, before, "UNTR") != null);
    // Git passes its protocol version and token to the hook. A call to this
    // hook writes the version into a marker file (even for a read-only scan).
    const hook = "git config --file .git/monitor.log probe.called";
    try repo.git(&.{ "config", "core.fsmonitor", hook });
    _ = try check(repo);
    try fails(error.FileNotFound, dir.access(io, ".git/monitor.log", .{}));
    try equal(before, try dir.readFileAlloc(io, ".git/index", repo.arena, .unlimited));
    try repo.git(&.{ "config", "--unset", "core.fsmonitor" });

    // Intent to add a tracked empty file preserves the exact stage listing,
    // but the next commit would still delete it.
    const stages = try repo.read(&.{ "ls-files", "--stage" });
    try repo.git(&.{ "rm", "-q", "--cached", "empty" });
    try repo.git(&.{ "add", "--intent-to-add", "empty" });
    try equal(stages, try repo.read(&.{ "ls-files", "--stage" }));
    try fails(error.IndexMismatch, check(repo));
    try repo.git(&.{ "restore", "--staged", "empty" });

    try repo.git(&.{ "config", "core.filemode", "false" });
    try dir.setFilePermissions(io, "input", .fromMode(0o700), .{});
    try equal("", try repo.read(&.{ "status", "--porcelain" }));
    try fails(error.PathMismatch, check(repo));
    try dir.setFilePermissions(io, "input", .fromMode(0o600), .{});

    inline for (.{ "assume-unchanged", "skip-worktree" }) |flag| {
        try write(dir, "extra", "pending");
        try repo.git(&.{ "add", "--intent-to-add", "extra" });
        try repo.git(&.{ "update-index", "--" ++ flag, "extra" });
        try equal("", try repo.read(&.{ "status", "--porcelain" }));
        try fails(error.IndexMismatch, check(repo));
        try repo.git(&.{ "update-index", "--no-" ++ flag, "extra" });
        try repo.git(&.{ "restore", "--staged", "extra" });
        try dir.deleteFile(io, "extra");
        try repo.git(&.{ "update-index", "--" ++ flag, "input" });
        try write(dir, "input", "modified");
        try equal("", try repo.read(&.{ "status", "--porcelain" }));
        try fails(error.BlobMismatch, check(repo));
        try write(dir, "input", "original");
        try repo.git(&.{ "update-index", "--no-" ++ flag, "input" });
        _ = try check(repo);
    }
}

fn checkNames(repo: *const Repo) !void {
    const dir = repo.dir;
    try repo.git(&.{ "config", "core.ignorecase", "true" });
    try dir.rename("input", dir, "Input", io);
    // The new spelling can appear untracked. On insensitive volumes opening
    // the original path still works, so check its literal spelling too.
    if (check(repo)) |_| return error.AcceptedRename else |err| switch (err) {
        error.PathMismatch, error.DirtyCheckout => {},
        else => return err,
    }
    try dir.rename("Input", dir, "input", io);
    dir.access(io, "Input", .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        try write(dir, "Input", "untracked");
        try fails(error.DirtyCheckout, check(repo));
        try dir.deleteFile(io, "Input");
    };

    try dir.rename("src/local.zig", dir, "src/Local.zig", io);
    try fails(error.DirtyCheckout, check(repo));
    try dir.rename("src/Local.zig", dir, "src/local.zig", io);
    _ = try check(repo);

    // A rule file can hide both itself and an unrelated file, even under an
    // untracked parent. An explicitly excluded output tree stays opaque.
    inline for (.{ "src", "new/sub" }) |parent| {
        try dir.createDirPath(io, parent);
        try write(dir, parent ++ "/extra", "extra");
        try write(dir, parent ++ "/.GITIGNORE", "*\n");
        try fails(error.DirtyCheckout, check(repo));
        try dir.deleteFile(io, parent ++ "/.GITIGNORE");
        try fails(error.DirtyCheckout, check(repo));
        try dir.deleteFile(io, parent ++ "/extra");
        _ = try check(repo);
    }
    try write(dir, "out/.GITIGNORE", "*\n");
    _ = try check(repo);

    // A Git scan can succeed with only a warning for an unreadable subtree.
    // A privileged user can still read the file and must also reject it.
    try dir.createDirPath(io, "locked");
    try write(dir, "locked/input", "hidden");
    try dir.setFilePermissions(io, "locked", .fromMode(0o100), .{});
    const result = check(repo);
    try dir.setFilePermissions(io, "locked", .fromMode(0o700), .{});
    if (result) |_| return error.SkippedDirectory else |err| switch (err) {
        error.GitFailed, error.DirtyCheckout => {},
        else => return err,
    }
    try dir.deleteFile(io, "locked/input");
}
