// The GitHub Docs workflow provides a freshly compiled reactor. Direct Vercel
// builds only run npm. Always read the input again, never reuse an old dist file.
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const docs = dirname(fileURLToPath(import.meta.url))
const { outputDirectory } = JSON.parse(readFileSync(join(docs, 'vercel.json'), 'utf8'))
// Vocs snapshots dist/public into Vercel's Build Output directory before
// this script runs. Updating dist/public alone leaves the deployed site stale.
const sites = [join(docs, outputDirectory)]
if (process.env.VERCEL) sites.push(join(docs, '.vercel/output/static'))
for (const site of sites) {
  if (!existsSync(join(site, 'play/index.html'))) throw new Error(`Missing playground page in ${site}`)
}

const asset = 'wasm/guillotine_mini.wasm'
const staged = join(docs, 'public', asset)
const requireStaged = process.env.GITHUB_ACTIONS === 'true' && process.env.GITHUB_WORKFLOW === 'Docs'
const source = requireStaged || existsSync(staged) ? staged : fileURLToPath(import.meta.resolve('@tevm/guillotine-mini/wasm'))
const bytes = readFileSync(source)
const exports = new Map(WebAssembly.Module.exports(new WebAssembly.Module(bytes))
  .map(item => [item.name, item.kind]))
if (exports.get('memory') !== 'memory') throw new Error('Missing playground reactor memory')
for (const name of ['_initialize', 'evm_create', 'evm_execute', 'evm_set_storage', 'evm_get_trace_json', 'evm_call_ffi', 'evm_continue_ffi']) {
  if (exports.get(name) !== 'function') throw new Error(`Invalid playground reactor at ${source}, missing ${name}`)
}
for (const site of sites) {
  const output = join(site, asset)
  mkdirSync(dirname(output), { recursive: true })
  writeFileSync(output, bytes)
}
console.log(`Playground WASM (${bytes.length} bytes) from ${source === staged ? 'docs/public' : '@tevm/guillotine-mini'}`)
