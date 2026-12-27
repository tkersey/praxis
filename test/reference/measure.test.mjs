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

  // Notify the wrapper only after installing the child's termination handler.
  writeFileSync(join(root, "zig"), `#!/bin/sh
if [ "$1" = version ]; then cat .zigversion; exit; fi
pwd > "$TMPDIR/snapshot"
trap 'echo stopped > "$TMPDIR/result"; exit 1' TERM
sleep 3 &
sleeper=$!
kill -HUP "$PPID"
wait "$sleeper"
`, { mode: 0o700 })
  const result = spawnSync(process.execPath, ["tools/measure.mjs"], {
    cwd, env: { ...env, TMPDIR: root, PATH: root + delimiter + env.PATH }, encoding: "utf8",
  })
  assert.equal(result.status, 1, result.stderr)
  assert.match(result.stderr, /Benchmark stopped: SIGHUP/)
  assert.equal(result.stdout, "")
  assert.equal(readFileSync(join(root, "result"), "utf8"), "stopped\n")
  assert(!existsSync(readFileSync(join(root, "snapshot"), "utf8").trim()))
})
