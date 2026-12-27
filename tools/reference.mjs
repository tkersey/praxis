// Verify the comparison inputs without linking or executing a reference product.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { readFileSync, statSync } from "node:fs"
import { fileURLToPath } from "node:url"

const root = fileURLToPath(new URL("../", import.meta.url))
const read = path => readFileSync(root + path, "utf8")
function manifest(name) {
  const data = JSON.parse(read("test/reference/" + name + ".v1.json"))
  assert.equal(data.version, 1)
  return data
}

const assumptions = manifest("assumptions")
const comparison = manifest("comparison")
const measurement = manifest("measurement")
assert.equal(assumptions.zig, read(".zigversion").trim())
assert.equal(assumptions.profile, measurement.profile)
assert(statSync(root + measurement.generator).isFile())
const build = read("build.zig")
for (const { fixture, suite } of assumptions.controls) {
  assert(statSync(root + fixture).isFile(), fixture)
  assert(build.includes('b.step("' + suite + '"'), suite)
}

const { horos, kosmos, protean, revisions } = comparison
const groups = { horos, kosmos, original: protean.original, updated: protean.updated }
const keys = Object.keys(groups)
const rows = [...horos, ...kosmos, ...protean.shared, ...protean.original, ...protean.updated]
assert.equal(comparison.disposition, "open")
assert.equal(new Set(rows.map(row => row.id)).size, rows.length)
assert.equal(new Set(Object.values(revisions)).size, keys.length)
for (const key of keys) {
  assert.match(revisions[key], /^[a-f0-9]{40}$/)
  assert(groups[key].length)
}
assert(protean.shared.length)
for (const row of rows) {
  for (const field of ["id", "caller", "observation", "fixture", "command", "praxis", "gap"]) {
    assert(row[field]?.trim(), row.id + " missing " + field)
  }
  assert.match(row.fixture, /^[A-Za-z0-9_./-]+$/)
  assert(!row.fixture.startsWith("/") && !row.fixture.split("/").includes(".."))
}

const dirs = process.argv.slice(2)
if (dirs.length) {
  assert.equal(dirs.length, keys.length, "Supply Horos, Kosmos, original Protean and updated Protean checkouts in order")
  for (const [i, key] of keys.entries()) {
    const git = (...args) => execFileSync("git", args, { cwd: dirs[i], encoding: "utf8" }).trim()
    assert.equal(git("rev-parse", "--show-prefix"), "", key)
    assert.equal(git("rev-parse", "HEAD"), revisions[key], key)
    assert.equal(git("status", "--porcelain", "--untracked-files=all"), "", key + " has local changes")
    const files = new Set(git("ls-tree", "-r", "-z", "--name-only", "HEAD").split("\0"))
    const checks = key === "original" || key === "updated" ? protean.shared.concat(groups[key]) : groups[key]
    for (const { fixture } of checks) {
      assert(files.has(fixture) && statSync(dirs[i] + "/" + fixture).isFile(), key + " missing " + fixture)
    }
    console.log(key, revisions[key], checks.length, "fixture references verified")
  }
}
console.log(rows.length, "open comparisons.", dirs.length ? "Reference results require separate runs." : "No reference checkouts supplied.")
