import { WASI } from "node:wasi"
import { readFileSync } from "node:fs"
import { dirname, basename, resolve } from "node:path"

const [, , executable, ...inputs] = process.argv
const dir = resolve(dirname(inputs[0]))
if (inputs.some(file => resolve(dirname(file)) !== dir)) throw new Error("Inputs must share one fixture directory")
const wasi = new WASI({
  version: "preview1",
  args: ["recover", ...inputs.map(file => basename(file))],
  preopens: { ".": dir },
})
const { instance } = await WebAssembly.instantiate(readFileSync(executable), wasi.getImportObject())
process.exitCode = wasi.start(instance)
