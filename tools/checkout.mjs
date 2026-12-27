import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { constants, copyFileSync, lstatSync, mkdirSync, readdirSync, realpathSync, statSync } from "node:fs"
import { basename, delimiter, dirname, isAbsolute, join, sep } from "node:path"

// Anchor relative inputs at the caller. Leave symlinks and .. for the OS.
export const fromCaller = path => isAbsolute(path) ? path : process.cwd() + sep + path

export function toolEnvironment() {
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^GIT_/i.test(key)))
  if (env.PATH !== undefined) env.PATH = env.PATH.split(delimiter).map(fromCaller).join(delimiter)
  return env
}

// Git must answer for this checkout, even when invoked from another Git command.
export function checkout(directory, required, snapshot) {
  const cwd = realpathSync(directory)
  const env = toolEnvironment()
  const utf8 = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true })
  const git = (...args) => {
    const result = spawnSync("git", ["--no-replace-objects", "--no-optional-locks",
      "-c", "core.untrackedCache=false", "-c", "core.fsmonitor=false", "-c", "core.ignoreCase=false",
      ...args], { cwd, env })
    if (result.error) throw result.error
    // Status can return success and empty stdout after skipping an unreadable directory.
    assert(result.status === 0 && !result.stderr.length, result.stderr.toString() || "Git failed")
    return utf8.decode(result.stdout).replace(/\n$/, "")
  }
  const root = statSync(git("rev-parse", "--show-toplevel"), { bigint: true })
  const supplied = statSync(cwd, { bigint: true })
  assert(root.dev === supplied.dev && root.ino === supplied.ino, "expected checkout root")
  const commit = git("rev-parse", "--verify", "HEAD^{commit}")
  const tree = git("rev-parse", commit + "^{tree}")
  const directories = new Map()
  function entries(parent) {
    if (!directories.has(parent)) {
      const names = new Set(readdirSync(join(cwd, parent)))
      // Git can open .GITIGNORE as .gitignore even with ignoreCase disabled.
      assert(names.has(".gitignore") || !lstatSync(join(cwd, parent, ".gitignore"), { throwIfNoEntry: false }),
        "expected clean checkout, ambiguous ignore file in " + parent)
      directories.set(parent, names)
    }
    return directories.get(parent)
  }
  // A rule file can ignore itself even in a wholly untracked directory.
  // Ask for matching paths so explicitly excluded build trees stay opaque.
  for (const record of git("status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching").split("\0")) {
    if (!record) continue
    assert(record.startsWith("!! "), "expected clean checkout")
    entries(dirname(record.slice(3)))
  }

  // Porcelain can hide intent-to-add entries and local edits. Compare both
  // the staged inventory and the actual directory entries with the commit.
  const index = git("ls-files", "--stage", "-z").split("\0")
  const blobs = new Map()
  for (const entry of git("ls-tree", "-rtz", tree).split("\0")) {
    if (!entry) continue
    const tab = entry.indexOf("\t")
    const path = entry.slice(tab + 1)
    const [mode, kind, oid] = entry.slice(0, tab).split(" ")
    const parent = dirname(path)
    assert(entries(parent).has(basename(path)), "missing exact path " + path)
    const stat = lstatSync(join(cwd, path))
    if (kind === "tree") {
      assert(stat.isDirectory(), path)
      if (snapshot) mkdirSync(join(snapshot, path))
    } else {
      assert(kind === "blob" && stat.isFile(), path)
      assert.equal(index[blobs.size], mode + " " + oid + " 0\t" + path, "index mismatch " + path)
      assert.equal(stat.mode & 0o100 ? "100755" : "100644", mode, path)
      blobs.set(path, oid)
    }
  }
  assert.equal(index.length, blobs.size + 1, "unexpected index entries")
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
