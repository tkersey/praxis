import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import test from "node:test"

test("named pins, controls and generator describe the commands actually used", t => {
  const cwd = mkdtempSync(join(tmpdir(), "praxis-inventory-"))
  t.after(() => rmSync(cwd, { recursive: true, force: true }))
  for (const path of [".zigversion", "tools", "test/reference", "test/cases"]) {
    cpSync(new URL("../../" + path, import.meta.url), join(cwd, path), { recursive: true })
  }
  const check = () => spawnSync(process.execPath, ["tools/reference.mjs"], { cwd, encoding: "utf8" })
  function reject(name, alter, reason) {
    const path = join(cwd, "test/reference/" + name + ".v1.json")
    const original = readFileSync(path)
    const data = JSON.parse(original)
    alter(data)
    writeFileSync(path, JSON.stringify(data))
    const result = check()
    assert.equal(result.status, 1)
    assert.match(result.stderr, reason)
    writeFileSync(path, original)
  }
  assert.equal(check().status, 0)
  reject("comparison", ({ revisions }) => {
    revisions.previous = revisions.updated
    revisions.updated = revisions.original
  }, /revision names/)
  reject("comparison", ({ revisions }) => { revisions.updated = revisions.original }, /distinct reference commits/)
  reject("assumptions", ({ controls }) => {
    controls["test/cases/context_routes.zig"] = { suite: "test-boundary" }
  }, /context_routes/)
  reject("measurement", data => { data.generator = "apps/demo.zig" }, /benchmark generator/)
  reject("measurement", data => { data.seed = 1 }, /seed/)
  reject("measurement", data => { data.concurrency = 2 }, /concurrency/)
  reject("assumptions", data => { delete data.observers }, /observers/)
  reject("assumptions", data => { data.effects = {} }, /effects/)
  assert.equal(check().status, 0)
})
