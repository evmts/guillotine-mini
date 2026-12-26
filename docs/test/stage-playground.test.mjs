// Run after npm ci in docs/. Use a scratch site so existing output stays intact.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

test('direct builds get the packaged WASM, GitHub Docs requires its own reactor', t => {
  const docs = fileURLToPath(new URL('../', import.meta.url))
  const dir = mkdtempSync(join(docs, '.stage-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const script = join(dir, 'stage-playground.mjs')
  copyFileSync(join(docs, 'stage-playground.mjs'), script)
  writeFileSync(join(dir, 'vercel.json'), JSON.stringify({ outputDirectory: 'site' }))
  const run = (github = false, vercel = '') => execFileSync(process.execPath, [script], {
    env: { ...process.env, VERCEL: vercel, GITHUB_ACTIONS: String(github), GITHUB_WORKFLOW: 'Docs' },
    stdio: 'pipe', encoding: 'utf8',
  })
  assert.throws(() => run(), /Missing playground page/)
  mkdirSync(join(dir, 'site/play'), { recursive: true })
  writeFileSync(join(dir, 'site/play/index.html'), '<title>Playground</title>')
  const output = join(dir, 'site/wasm/guillotine_mini.wasm')
  const pinned = readFileSync(new URL(import.meta.resolve('@tevm/guillotine-mini/wasm')))
  run()
  assert.deepEqual(readFileSync(output), pinned)
  assert.throws(() => run(false, '1'), /Missing playground page/)
  const hosted = join(dir, '.vercel/output/static')
  mkdirSync(join(hosted, 'play'), { recursive: true })
  copyFileSync(join(dir, 'site/play/index.html'), join(hosted, 'play/index.html'))
  const deployed = join(hosted, 'wasm/guillotine_mini.wasm')
  run(false, '1')
  assert.deepEqual(readFileSync(deployed), pinned)
  assert.throws(() => run(true), /ENOENT/)
  mkdirSync(join(dir, 'public/wasm'), { recursive: true })
  const staged = join(dir, 'public/wasm/guillotine_mini.wasm')
  writeFileSync(staged, 'corrupt')
  assert.throws(() => run(), /CompileError/)
  // A valid custom section makes the staged bytes distinct from the package.
  const fresh = Buffer.concat([pinned, Buffer.from([0, 2, 1, 120])])
  writeFileSync(staged, fresh)
  for (const github of [false, true]) {
    run(github, '1')
    assert.deepEqual(readFileSync(deployed), fresh)
    assert.deepEqual(readFileSync(output), fresh)
  }
})
