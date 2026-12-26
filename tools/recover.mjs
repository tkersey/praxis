import { WASI } from "node:wasi"
import { readFileSync } from "node:fs"
import { dirname, basename, resolve } from "node:path"

const [, , executable, snapshot] = process.argv
const wasi = new WASI({
  version: "preview1",
  args: ["recover", basename(snapshot)],
  preopens: { ".": resolve(dirname(snapshot)) },
})
const { instance } = await WebAssembly.instantiate(readFileSync(executable), wasi.getImportObject())
process.exitCode = wasi.start(instance)
