// Verify the comparison inputs without linking or executing a reference product.
import assert from "node:assert/strict"
import { checkout } from "./checkout.mjs"
import { workload } from "./workload.mjs"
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
assert.equal(assumptions.zig, read(".zigversion").trim())
assert.equal(assumptions.profile, workload.profile)
for (const key of ["inputs", "observers", "identity", "ownership", "limits", "effects"]) {
  assert(typeof assumptions[key] === "string" && assumptions[key].trim(), key)
}
assert(Object.keys(assumptions.controls).length)
for (const [fixture, check] of Object.entries(assumptions.controls)) {
  assert.match(fixture, /^test\/cases\/[a-z0-9_]+\.zig$/)
  assert(statSync(root + fixture).isFile(), fixture)
  assert(typeof check === "string" && check.trim(), fixture)
}

const { horos, kosmos, protean, revisions } = comparison
const groups = { horos, kosmos, original: protean.original, updated: protean.updated }
const keys = Object.keys(groups)
const rows = [...horos, ...kosmos, ...protean.shared, ...protean.original, ...protean.updated]
assert.equal(comparison.disposition, "open")
assert.equal(new Set(rows.map(row => row.id)).size, rows.length)
assert.deepEqual(Object.keys(revisions).sort(), [...keys].sort(), "revision names")
assert.equal(new Set(keys.map(key => revisions[key])).size, keys.length, "distinct reference commits")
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
    const checks = key === "original" || key === "updated" ? protean.shared.concat(groups[key]) : groups[key]
    const source = checkout(dirs[i], checks.map(row => row.fixture))
    assert.equal(source.commit, revisions[key], key)
    process.stdout.write([key, revisions[key], checks.length, "fixture references verified"].join(" ") + "\n")
  }
}
const status = dirs.length ? "Reference results require separate runs." : "No reference checkouts supplied."
process.stdout.write(`${rows.length} open comparisons. ${status}\n`)
