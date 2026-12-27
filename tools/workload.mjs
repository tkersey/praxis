import assert from "node:assert/strict"
import { readFileSync } from "node:fs"

export const manifest = "test/reference/measurement.v1.json"
export const command = ["zig", "build", "bench-context", "-Doptimize=ReleaseSafe"]
export const workload = JSON.parse(readFileSync(new URL("../" + manifest, import.meta.url), "utf8"))
assert.equal(workload.version, 1)
assert.equal(workload.profile, "finite")
assert.equal(workload.generator, command.join(" "), "benchmark generator")
assert.equal(workload.seed, null, "the generator uses no seed")
assert.equal(workload.concurrency, 1, "benchmark concurrency")
