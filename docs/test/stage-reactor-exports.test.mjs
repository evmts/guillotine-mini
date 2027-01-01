// Offline contract for the staging script. No installed reactor or site build required.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'

const FUNC = 0
const MEMORY = 2
const required = [
  ['memory', MEMORY],
  ['_initialize', FUNC],
  ['evm_create', FUNC],
  ['evm_execute', FUNC],
  ['evm_set_storage', FUNC],
  ['evm_get_trace_json', FUNC],
  ['evm_call_ffi', FUNC],
  ['evm_continue_ffi', FUNC],
]

// One function and one memory, each at index zero in its own index space.
// Aliases let us vary export names and kinds while keeping the module valid.
function reactor(exports) {
  const entries = exports.flatMap(([name, kind]) => [name.length, ...Buffer.from(name), kind, 0])
  assert.ok(entries.length + 1 < 128, 'section sizes must fit in a single LEB128 byte')
  const sections = [
    [0, 97, 115, 109, 1, 0, 0, 0], // WebAssembly header
    [1, 4, 1, 0x60, 0, 0], // type () -> ()
    [3, 2, 1, 0], // one function of type 0
    [5, 3, 1, 0, 1], // one memory with one initial page
    [7, entries.length + 1, exports.length, ...entries],
    [10, 4, 1, 2, 0, 0x0b], // empty function body
  ]
  const bytes = Buffer.from(sections.flat())
  assert.ok(WebAssembly.validate(bytes))
  return bytes
}

test('a missing or mistyped reactor export leaves both previously staged assets intact', t => {
  const dir = mkdtempSync(join(tmpdir(), 'docs-reactor-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const script = join(dir, 'stage-playground.mjs')
  copyFileSync(new URL('../stage-playground.mjs', import.meta.url), script)
  writeFileSync(join(dir, 'vercel.json'), JSON.stringify({ outputDirectory: 'site' }))
  const asset = 'wasm/guillotine_mini.wasm'
  mkdirSync(join(dir, 'public/wasm'), { recursive: true })
  const outputs = ['site', '.vercel/output/static'].map(site => {
    mkdirSync(join(dir, site, 'play'), { recursive: true })
    writeFileSync(join(dir, site, 'play/index.html'), '<title>Playground</title>')
    return join(dir, site, asset)
  })

  function stage(bytes) {
    writeFileSync(join(dir, 'public', asset), bytes)
    return spawnSync(process.execPath, [script], {
      cwd: dir,
      env: { GITHUB_ACTIONS: 'true', GITHUB_WORKFLOW: 'Docs', VERCEL: '1' },
      encoding: 'utf8',
    })
  }

  const baseline = reactor(required)
  const result = stage(baseline)
  assert.equal(result.status, 0, result.stderr)
  for (const output of outputs) assert.deepEqual(readFileSync(output), baseline)

  for (const [name, kind] of required) {
    const missing = required.filter(([key]) => key !== name)
    const otherKind = kind === FUNC ? MEMORY : FUNC
    const wrongKind = required.map(([key, type]) => [key, key === name ? otherKind : type])
    for (const [fault, exports] of [
      ['missing', missing],
      ['wrong kind', wrongKind],
    ]) {
      const context = name + ' ' + fault
      const rejected = stage(reactor(exports))
      assert.equal(rejected.status, 1, context)
      const error =
        kind === MEMORY
          ? /Error: Missing playground reactor memory/
          : new RegExp('Error: Invalid playground reactor .*missing ' + name)
      assert.match(rejected.stderr, error, context)
      for (const output of outputs) assert.deepEqual(readFileSync(output), baseline, context)
    }
  }
})
