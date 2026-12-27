// A single offline sample of the finite implementation, with its environment.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { mkdtempSync, readFileSync, rmSync, statfsSync } from "node:fs"
import { cpus, totalmem, release, platform, tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { checkout } from "./checkout.mjs"

const cwd = fileURLToPath(new URL("../", import.meta.url))

// Replay the source word directly after timing. Each table is a sequence
// of base-(2 * controls) digits indexed by letter, then by current control.
function scan(table, controls, word) {
  const radix = 2 * controls
  const rules = Array.from({ length: radix }, () => {
    const rule = table % radix
    table = Math.floor(table / radix)
    return rule
  })
  let state = 0, matches = 0
  for (const letter of word) {
    const rule = rules[(letter === "a" ? 0 : controls) + state]
    if (rule >= controls) matches++
    state = rule % controls
  }
  return matches >= 2
}

const ids = count => Array.from({ length: count }, (_, id) => id)
const families = new Map([
  ["193", [2, [193]]],
  ["193,59", [2, [193, 59]]],
  ["pure", [1, ids(4)]],
  ["full", [2, ids(256)]],
])

const workload = JSON.parse(readFileSync(cwd + "test/reference/measurement.v1.json", "utf8"))
const inputs = [".zigversion", "build.zig", "build.zig.zon", "tools/measure.mjs", "tools/checkout.mjs",
  "test/reference/measurement.v1.json", workload.generator]
const zig = execFileSync("zig", ["version"], { cwd, encoding: "utf8" }).trim()
assert.equal(zig, readFileSync(cwd + ".zigversion", "utf8").trim())
const environment = {
  cpu: cpus()[0].model,
  logical_cpus: cpus().length,
  memory_bytes: totalmem(),
  os: platform(),
  release: release(),
  external_limits: process.env.PRAXIS_RESOURCE_LIMITS ?? "unspecified",
  zig,
  node: process.version,
}
const args = ["zig", "build", "bench-context", "-Doptimize=ReleaseSafe"]
assert.equal(workload.version, 1)
assert.equal(args.join(" "), workload.command)

// An ignored file can satisfy a transitive import in an otherwise clean tree.
// Give Zig only the checked files and a fresh local cache.
function measure() {
  const snapshot = mkdtempSync(join(tmpdir(), "praxis-measure-"))
  try {
    const source = checkout(cwd, inputs, snapshot)
    const { ZIG_LOCAL_CACHE_DIR, ...env } = process.env
    environment.filesystem_type = statfsSync(snapshot).type
    const start = new Date().toISOString()
    const output = execFileSync(args[0], args.slice(1), { cwd: snapshot, env, encoding: "utf8" })
    const samples = output.trim().split("\n").map(line => JSON.parse(line))
    return { start, source, samples }
  } finally {
    rmSync(snapshot, { recursive: true, force: true })
  }
}

const { start, source, samples } = measure()
assert.deepEqual(checkout(cwd, inputs), source)
assert.deepEqual(workload.order, [...families.keys()])
assert.deepEqual(samples.map(row => row.family), workload.order)
const history = workload.history
assert.equal(history.selector_order, "round_robin_from_zero")
const word = history.prefix.padEnd(history.pushes, history.padding_letter)
assert.equal(word.length, history.pushes)
assert.match(word, /^[ab]+$/)
for (const row of samples) {
  assert.equal(row.version, workload.version)
  assert.equal(row.zig, zig)
  assert.equal(row.mode, "safe")
  for (const [key, value] of Object.entries(history)) assert.equal(row[key], value, key)
  const [controls, tables] = families.get(row.family)
  assert.equal(row.program, "Praxis/LateMatch/1", "program")
  assert.equal(row.controls, controls, "controls")
  assert.equal(row.classifiers, tables.length, "classifiers")
  const answers = tables.map(table => scan(table, controls, word))
  assert.equal(row.first_selector, 0, "first_selector")
  assert.equal(row.first_answer, answers[0], "first_answer")
  let accepted = 0
  for (let i = 0; i < history.restore_finish_trials; i++) {
    if (answers[i % answers.length]) accepted++
  }
  assert.equal(row.accepted, accepted, "accepted")
  for (const phase of Object.keys(workload.phases)) {
    assert(Number.isSafeInteger(row[phase]) && row[phase] >= 0, phase)
  }
}
console.log(JSON.stringify({ start, source, environment, workload, samples }, null, 2))
