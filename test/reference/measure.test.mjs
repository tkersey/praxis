import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import { cpSync, existsSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs"
import { delimiter, join } from "node:path"
import test from "node:test"
import { repository } from "./fixture.mjs"

const posix = { skip: process.platform === "win32" }

function benchmark(t, build, { link = false, ...overrides } = {}) {
  const { root, cwd, git, commit } = repository(t)
  for (const path of [".zigversion", "build.zig", "build.zig.zon", "tools", "test/reference/measurement.v1.json"]) {
    cpSync(new URL("../../" + path, import.meta.url), join(cwd, path), { recursive: true })
  }
  git("add", ".")
  commit()
  let bin = root
  if (link) {
    mkdirSync(join(root, "installed/lib"), { recursive: true })
    symlinkSync("installed/lib", join(root, "current"))
    // Lexically cancelling current/.. would select the wrong executable.
    writeFileSync(join(root, "zig"), "#!/bin/sh\nexit 99\n", { mode: 0o700 })
    // Node also normalizes the entry script name. Pass it an unambiguous path.
    writeFileSync(join(root, "installed/zig"), '#!/bin/sh\nexec node "$TMPDIR/driver.cjs" "$@"\n', { mode: 0o700 })
    bin = join(root, "current") + "/.."
  }
  writeFileSync(join(root, link ? "driver.cjs" : "zig"), `#!/usr/bin/env node
const fs = require("node:fs")
if (process.argv[2] === "version") {
  process.stdout.write(fs.readFileSync(".zigversion"))
} else {
  fs.writeFileSync(process.env.TMPDIR + "/snapshot", process.cwd())
  ${build}
}
`, { mode: 0o700 })
  const result = spawnSync(process.execPath, ["tools/measure.mjs"], {
    cwd, env: { ...process.env, TMPDIR: root, PATH: bin + delimiter + process.env.PATH, ...overrides }, encoding: "utf8",
  })
  assert.equal(result.status, 1, result.stderr)
  assert.equal(result.stdout, "")
  const snapshot = join(root, "snapshot")
  assert(existsSync(snapshot), result.stderr)
  assert(!existsSync(readFileSync(snapshot, "utf8")))
  return { root, cwd, result }
}

test("a terminal hangup stops the private build and removes its checkout", posix, t => {
  // A waiting shell can exit before its own TERM trap runs.
  const { root, result } = benchmark(t, `
    process.once("SIGTERM", () => {
      fs.writeFileSync(process.env.TMPDIR + "/result", "stopped")
      process.exit(1)
    })
    setTimeout(() => process.exit(2), 10000)
    process.kill(process.ppid, "SIGHUP")
  `)
  assert.match(result.stderr, /Benchmark stopped: SIGHUP/)
  assert.equal(readFileSync(join(root, "result"), "utf8"), "stopped")
})

test("the caller selects Zig through a symlink followed by ..", posix, t => {
  const { result } = benchmark(t, "process.exit(73)", { link: true })
  assert.match(result.stderr, /Benchmark stopped: 73/)
})

test("the private build leaves a checkout-relative cache untouched", posix, t => {
  const { cwd, result } = benchmark(t, `
    fs.mkdirSync(process.env.ZIG_GLOBAL_CACHE_DIR, { recursive: true })
    process.exit(72)
  `, { ZIG_GLOBAL_CACHE_DIR: "zig-cache" })
  assert.match(result.stderr, /Benchmark stopped: 72/)
  assert(!existsSync(join(cwd, "zig-cache")))
})

test("losing the build driver also stops a worker that closed stdout", posix, t => {
  // The worker signals readiness by stopping its driver. Its inherited
  // stderr keeps spawnSync waiting until it is killed or reports escape.
  const { root, result } = benchmark(t, `
    require("node:child_process").spawn(process.execPath, ["-e", \`
      require("node:fs").writeFileSync(process.env.TMPDIR + "/ready", "")
      setTimeout(() => console.error("survived driver"), 3000)
      process.kill(process.ppid, "SIGTERM")
    \`], { stdio: ["ignore", "ignore", "inherit"] })
  `)
  assert(existsSync(join(root, "ready")))
  assert.match(result.stderr, /Benchmark stopped: SIGTERM/)
  assert.doesNotMatch(result.stderr, /survived driver/)
})
