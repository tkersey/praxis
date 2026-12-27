// A single offline sample of the finite implementation, with its environment.
import assert from "node:assert/strict"
import { execFileSync, spawn } from "node:child_process"
import { once } from "node:events"
import { mkdtempSync, readFileSync, rmSync, statfsSync } from "node:fs"
import { cpus, totalmem, release, platform, tmpdir } from "node:os"
import { delimiter, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { checkout } from "./checkout.mjs"
import { command, manifest, workload } from "./workload.mjs"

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

const inputs = [".zigversion", "build.zig", "build.zig.zon", "tools/measure.mjs", "tools/checkout.mjs",
  "tools/workload.mjs", manifest]
const [program, ...args] = command
// Keep the selected toolchain when moving the build to a private directory.
const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^ZIG_LOCAL_CACHE_DIR$/i.test(key)))
if (env.PATH !== undefined) env.PATH = env.PATH.split(delimiter).map(dir => resolve(cwd, dir)).join(delimiter)
for (const key of ["ZIG_LIB_DIR", "ZIG_GLOBAL_CACHE_DIR", "ZIG_LIBC", "ZIG_LOCAL_PKG_DIR"]) {
  if (env[key]) env[key] = resolve(cwd, env[key])
}
const zig = execFileSync(program, ["version"], { cwd, env, encoding: "utf8" }).trim()
assert.equal(zig, readFileSync(cwd + ".zigversion", "utf8").trim())
const processors = cpus()
const environment = {
  cpu: processors[0]?.model ?? null,
  logical_cpus: processors.length || null,
  memory_bytes: totalmem(),
  os: platform(),
  release: release(),
  external_limits: process.env.PRAXIS_RESOURCE_LIMITS ?? "unspecified",
  zig,
  node: process.version,
}

// A clean checkout can still satisfy an import from an ignored file.
// Build with just the verified files and a fresh local cache.
async function measure() {
  const group = process.platform !== "win32"
  const signals = group ? ["SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM"] : ["SIGINT", "SIGTERM"]
  let child, interrupted
  function cancel(signal) {
    interrupted ??= signal
    if (!child?.pid) return
    try {
      if (group) process.kill(-child.pid, "SIGTERM")
      else child.kill()
    } catch (error) {
      if (error.code !== "ESRCH") throw error
    }
  }
  for (const signal of signals) process.on(signal, cancel)
  let snapshot
  try {
    snapshot = mkdtempSync(join(tmpdir(), "praxis-measure-"))
    const source = checkout(cwd, inputs, snapshot)
    environment.filesystem_type = statfsSync(snapshot).type
    const start = new Date().toISOString()
    child = spawn(program, args, { cwd: snapshot, env, detached: group, stdio: ["ignore", "pipe", "inherit"] })
    let output = ""
    child.stdout.setEncoding("utf8").on("data", chunk => { output += chunk })
    const [code, signal] = await once(child, "close")
    if (interrupted || code !== 0) throw new Error("Benchmark stopped: " + (interrupted ?? signal ?? code))
    const samples = output.trim().split("\n").map(line => JSON.parse(line))
    return { start, source, samples }
  } finally {
    if (snapshot) rmSync(snapshot, { recursive: true, force: true })
    for (const signal of signals) process.off(signal, cancel)
  }
}

const { start, source, samples } = await measure()
assert.deepEqual(checkout(cwd, inputs), source)
assert.deepEqual(workload.order, [...families.keys()])
assert.deepEqual(samples.map(row => row.family), workload.order)
const history = workload.history
assert.deepEqual(Object.keys(history).sort(), ["padding_letter", "prefix", "pushes", "restore_finish_trials", "selector_order"])
assert.equal(history.selector_order, "round_robin_from_zero")
const word = history.prefix.padEnd(history.pushes, history.padding_letter)
assert.equal(word.length, history.pushes)
assert.match(word, /^[ab]+$/)
for (const row of samples) {
  assert.equal(row.version, workload.version)
  assert.equal(row.zig, zig)
  assert.equal(row.mode, "safe")
  assert.deepEqual(Object.keys(row).filter(key => key.endsWith("_ns")).sort(), Object.keys(workload.phases).sort())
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
process.stdout.write(JSON.stringify({ start, source, environment, workload, samples }, null, 2) + "\n")
