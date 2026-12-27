import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { constants, copyFileSync, lstatSync, mkdirSync, realpathSync, statSync } from "node:fs"
import { join } from "node:path"

// Git must answer for this checkout, even when invoked from another Git command.
export function checkout(directory, required, snapshot) {
  const cwd = realpathSync(directory)
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith("GIT_")))
  const git = (...args) => {
    const result = spawnSync("git", ["--no-replace-objects", ...args], { cwd, env, encoding: "utf8" })
    if (result.error) throw result.error
    // Status can return success and empty stdout after skipping an unreadable directory.
    assert(result.status === 0 && !result.stderr, result.stderr || "Git failed")
    return result.stdout.replace(/\n$/, "")
  }
  const root = statSync(git("rev-parse", "--show-toplevel"), { bigint: true })
  const supplied = statSync(cwd, { bigint: true })
  assert(root.dev === supplied.dev && root.ino === supplied.ino, "expected checkout root")
  const commit = git("rev-parse", "HEAD")
  const tree = git("rev-parse", commit + "^{tree}")
  assert.equal(git("-c", "core.untrackedCache=false", "-c", "core.fsmonitor=false",
    "status", "--porcelain", "-z", "--untracked-files=all"), "", "expected clean checkout")

  // The index can omit local edits. Compare actual files to the committed tree.
  const blobs = new Map()
  for (const entry of git("ls-tree", "-rtz", tree).split("\0")) {
    if (!entry) continue
    const tab = entry.indexOf("\t")
    const path = entry.slice(tab + 1)
    const [mode, kind, oid] = entry.slice(0, tab).split(" ")
    const stat = lstatSync(join(cwd, path))
    if (kind === "tree") {
      assert(stat.isDirectory(), path)
      if (snapshot) mkdirSync(join(snapshot, path))
    } else {
      assert(kind === "blob" && stat.isFile(), path)
      assert.equal(stat.mode & 0o100 ? "100755" : "100644", mode, path)
      blobs.set(path, oid)
    }
  }
  for (const path of required) assert(blobs.has(path), "untracked input " + path)
  const paths = [...blobs.keys()]
  for (let i = 0; i < paths.length; i += 128) {
    const batch = paths.slice(i, i + 128)
    const actual = git("hash-object", "--no-filters", "--", ...batch).split("\n")
    for (const [j, path] of batch.entries()) {
      assert.equal(actual[j], blobs.get(path), path)
      if (snapshot) copyFileSync(join(cwd, path), join(snapshot, path), constants.COPYFILE_EXCL)
    }
  }
  return { commit, tree }
}
