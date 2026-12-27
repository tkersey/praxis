// Keep the group leader alive even if Zig's build driver dies before
// its compiler processes. Only this leader ever signals the whole group.
import { spawn } from "node:child_process"
import { command } from "./workload.mjs"

if (!process.send) throw new Error("Run tools/measure.mjs")
const killGroup = () => process.kill(-process.pid, "SIGKILL")
let interrupted, finished = false
function stop(signal) {
  if (interrupted || finished) return
  interrupted = signal
  setTimeout(killGroup, 2000).unref()
  process.kill(-process.pid, "SIGTERM")
}

for (const signal of ["SIGHUP", "SIGINT", "SIGQUIT", "SIGTERM"]) process.on(signal, stop)
process.on("disconnect", () => stop("disconnect"))
const [program, ...args] = command
const driver = spawn(program, args, { stdio: "inherit" })
driver.once("exit", (code, signal) => {
  finished = true
  if (!interrupted && code === 0) {
    if (process.connected) process.disconnect()
    return
  }
  // A worker can keep stdout open or close it and continue compiling.
  // Report the original cause before stopping every remaining member.
  if (process.connected) process.send(interrupted ?? signal ?? code, killGroup)
  else killGroup()
})
