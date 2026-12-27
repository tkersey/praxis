import assert from "node:assert/strict"
import { execFileSync, spawnSync } from "node:child_process"
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { delimiter, join } from "node:path"
import test from "node:test"

test("a terminal hangup stops the private build and removes its checkout", { skip: process.platform === "win32" }, t => {
  const root = mkdtempSync(join(tmpdir(), "praxis-hangup-"))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  const cwd = join(root, "work")
  mkdirSync(cwd)
  for (const path of [".zigversion", "build.zig", "build.zig.zon", "tools", "test/reference/measurement.v1.json"]) {
    cpSync(new URL("../../" + path, import.meta.url), join(cwd, path), { recursive: true })
  }
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^GIT_/i.test(key)))
  const git = (...args) => execFileSync("git", args, { cwd, env })
  git("init", "--template=", "-q")
  git("config", "core.autocrlf", "false")
  git("add", ".")
  git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "Fixture")

  // Use a single process. A waiting shell can reap its helper and exit
  // before its own TERM trap runs when both receive the group signal.
  writeFileSync(join(root, "zig"), `#!/usr/bin/env node
const fs = require("node:fs")
if (process.argv[2] === "version") {
  process.stdout.write(fs.readFileSync(".zigversion"))
} else {
  fs.writeFileSync(process.env.TMPDIR + "/snapshot", process.cwd())
  process.once("SIGTERM", () => {
    fs.writeFileSync(process.env.TMPDIR + "/result", "stopped")
    process.exit(1)
  })
  setTimeout(() => process.exit(2), 10000)
  process.kill(process.ppid, "SIGHUP")
}
`, { mode: 0o700 })
  const result = spawnSync(process.execPath, ["tools/measure.mjs"], {
    cwd, env: { ...env, TMPDIR: root, PATH: root + delimiter + env.PATH }, encoding: "utf8",
  })
  assert.equal(result.status, 1, result.stderr)
  assert.match(result.stderr, /Benchmark stopped: SIGHUP/)
  assert.equal(result.stdout, "")
  assert.equal(readFileSync(join(root, "result"), "utf8"), "stopped")
  assert(!existsSync(readFileSync(join(root, "snapshot"), "utf8").trim()))
})
