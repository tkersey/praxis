import assert from "node:assert/strict"
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import test from "node:test"
import { checkout } from "../../tools/checkout.mjs"
import { repository } from "./fixture.mjs"

test("the reported commit describes the supplied directory and its actual inputs", t => {
  const { cwd, git, commit } = repository(t)
  const file = join(cwd, "input")
  writeFileSync(file, "original")
  writeFileSync(join(cwd, ".gitignore"), "out/\n")
  mkdirSync(join(cwd, "src"))
  writeFileSync(join(cwd, "src/main.zig"), 'const dependency = @import("local.zig");')
  mkdirSync(join(cwd, ".git/info"), { recursive: true })
  writeFileSync(join(cwd, ".git/info/exclude"), "src/local.zig\n")
  writeFileSync(join(cwd, "src/local.zig"), "pub const local = true;")
  git("add", "input", ".gitignore", "src/main.zig")
  commit()
  const expected = { commit: git("rev-parse", "HEAD"), tree: git("rev-parse", "HEAD^{tree}") }
  const check = () => checkout(cwd, ["input"])
  assert.deepEqual(check(), expected)
  const nested = join(cwd, "out")
  mkdirSync(nested)
  const snapshot = mkdtempSync(join(nested, "snapshot-"))
  assert.deepEqual(checkout(cwd, ["input"], snapshot), expected)
  assert.deepEqual(readdirSync(join(snapshot, "src")), ["main.zig"])
  assert.deepEqual(readFileSync(join(snapshot, "src/main.zig")), readFileSync(join(cwd, "src/main.zig")))
  assert(!readdirSync(snapshot).includes("out"))
  assert.throws(() => checkout(nested, ["input"]), /checkout root/)
  assert.throws(() => checkout(cwd, ["out/missing"]), /untracked input/)
  git("config", "core.untrackedCache", "keep")
  git("update-index", "--untracked-cache")
  git("status", "--porcelain")
  const index = () => readFileSync(join(cwd, ".git/index"))
  const before = index()
  assert.deepEqual(check(), expected)
  assert.deepEqual(index(), before)

  // A monitor can change the checkout while Git is reading its index.
  const monitor = ".git/observe"
  writeFileSync(join(cwd, monitor), "#!/bin/sh\necho invoked >>monitor.log\nprintf 'token\\0'\n", { mode: 0o700 })
  git("config", "core.fsmonitor", monitor)
  assert.deepEqual(check(), expected)
  assert(!existsSync(join(cwd, "monitor.log")))
  assert.deepEqual(index(), before)
  git("config", "--unset", "core.fsmonitor")

  git("config", "core.ignorecase", "true")
  renameSync(file, join(cwd, "Input"))
  assert.throws(check)
  renameSync(join(cwd, "Input"), file)
  // A case-sensitive volume can contain both names even when Git folds them.
  const sibling = join(cwd, "Input")
  if (!existsSync(sibling)) {
    writeFileSync(sibling, "untracked", { flag: "wx" })
    assert.throws(check, /clean checkout/)
    rmSync(sibling)
    assert.deepEqual(check(), expected)
  }
  // The exact spelling of the ignored import matters on either filesystem.
  const local = join(cwd, "src/local.zig")
  const variant = join(cwd, "src/Local.zig")
  renameSync(local, variant)
  assert.throws(check, /clean checkout/)
  renameSync(variant, local)
  assert.deepEqual(check(), expected)
  // On insensitive volumes the rule can hide both itself and the extra file.
  for (const name of ["src", "new/sub"]) {
    const dir = join(cwd, name)
    mkdirSync(dir, { recursive: true })
    const extra = join(dir, "other.zig")
    const rules = join(dir, ".GITIGNORE")
    writeFileSync(extra, "extra")
    writeFileSync(rules, "*\n")
    assert.throws(check, /clean checkout/)
    rmSync(rules)
    assert.throws(check, /clean checkout/)
    rmSync(extra)
    assert.deepEqual(check(), expected)
  }
  writeFileSync(join(nested, ".GITIGNORE"), "*\n")
  assert.deepEqual(check(), expected)
  for (const flag of ["assume-unchanged", "skip-worktree"]) {
    const extra = join(cwd, "extra")
    writeFileSync(extra, "pending")
    git("add", "--intent-to-add", "extra")
    git("update-index", "--" + flag, "extra")
    assert.throws(check)
    git("update-index", "--no-" + flag, "extra")
    git("restore", "--staged", "extra")
    rmSync(extra)
    git("update-index", "--" + flag, "input")
    writeFileSync(file, "modified")
    assert.equal(git("status", "--porcelain"), "")
    assert.throws(check, /input/)
    writeFileSync(file, "original")
    git("update-index", "--no-" + flag, "input")
    assert.deepEqual(check(), expected)
  }
  const peer = join(nested, "peer")
  git("worktree", "add", "-q", "--detach", peer)
  assert.deepEqual(checkout(peer, ["input"]), expected)
  writeFileSync(join(peer, "input"), "changed")
  const previous = process.env.GIT_WORK_TREE
  try {
    process.env.GIT_WORK_TREE = peer
    assert.deepEqual(check(), expected)
    assert.throws(() => checkout(peer, ["input"]), /clean checkout/)
  } finally {
    if (previous === undefined) delete process.env.GIT_WORK_TREE
    else process.env.GIT_WORK_TREE = previous
  }
  git("-c", "tag.gpgSign=false", "tag", "raw-tree", "HEAD^{tree}")
  git("symbolic-ref", "HEAD", "refs/tags/raw-tree")
  assert.throws(check)
})
