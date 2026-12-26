// The GitHub docs job stages a fresh reactor. Direct Vercel builds only run npm.
// Select the source on every build so an old output cannot mask a missing input.
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const docs = dirname(fileURLToPath(import.meta.url))
const asset = 'wasm/guillotine_mini.wasm'
const staged = join(docs, 'public', asset)
const source = existsSync(staged) ? staged : fileURLToPath(import.meta.resolve('@tevm/guillotine-mini/wasm'))
const bytes = readFileSync(source)
const functions = new Set(WebAssembly.Module.exports(new WebAssembly.Module(bytes))
  .filter(item => item.kind === 'function').map(item => item.name))
for (const name of ['_initialize', 'evm_create', 'evm_execute', 'evm_set_storage', 'evm_get_trace_json', 'evm_call_ffi']) {
  if (!functions.has(name)) throw new Error(`Invalid playground reactor at ${source}, missing ${name}`)
}
const output = join(docs, 'dist/public', asset)
mkdirSync(dirname(output), { recursive: true })
writeFileSync(output, bytes)
console.log(`Playground WASM (${bytes.length} bytes) from ${source === staged ? 'docs/public' : '@tevm/guillotine-mini'}`)
