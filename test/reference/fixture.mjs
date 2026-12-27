import { execFileSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"

// Give setup and the tool under test the same empty Git configuration.
export function repository(t) {
  const root = mkdtempSync(join(tmpdir(), "praxis-checkout-"))
  const cwd = join(root, "work")
  const previous = process.env
  t.after(() => {
    process.env = previous
    rmSync(root, { recursive: true, force: true })
  })
  const env = Object.fromEntries(Object.entries(previous).filter(([key]) => !/^GIT_/i.test(key)))
  env.HOME = env.XDG_CONFIG_HOME = root
  process.env = env
  mkdirSync(cwd)
  const git = (...args) => execFileSync("git", args, { cwd, env, encoding: "utf8" }).trim()
  git("init", "--template=", "-q")
  git("config", "core.autocrlf", "false")
  git("config", "core.hooksPath", "/dev/null")
  const commit = () => git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
    "-c", "commit.gpgSign=false", "commit", "-qm", "Fixture")
  return { root, cwd, git, commit }
}
