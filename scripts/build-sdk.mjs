#!/usr/bin/env node
// Builds the published `@tevm/guillotine-mini` ESM bundle and TypeScript `.d.ts`
// declarations under `dist/` with `.js` relative import specifiers so consumers
// using Node.js and `tsc` (`moduleResolution: "NodeNext"` / `"Bundler"`) work
// without `allowImportingTsExtensions`.
import { spawnSync } from 'node:child_process'
import { existsSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const root = fileURLToPath(new URL('../', import.meta.url))
const distDir = resolve(root, 'dist')
const entrypoints = ['index', 'evm', 'abi', 'wasi-shim', 'precompiles', 'fork']

function run(command, args) {
  const result = spawnSync(command, args, { cwd: root, stdio: 'inherit' })
  if (result.error) {
    throw result.error
  }
  if (result.status !== 0) {
    process.exit(result.status ?? 1)
  }
}

rmSync(distDir, { recursive: true, force: true })

const bunBin = process.env.BUN ?? 'bun'
run(bunBin, [
  'build',
  '--target=browser',
  '--format=esm',
  '--splitting',
  '--root',
  './ts',
  '--outdir',
  './dist',
  ...entrypoints.map(name => `./ts/${name}.ts`),
])

const localTsc = resolve(root, 'node_modules/.bin/tsc')
if (existsSync(localTsc)) {
  run(localTsc, ['-p', 'ts/tsconfig.build.json'])
} else {
  run(bunBin, ['x', 'tsc', '-p', 'ts/tsconfig.build.json'])
}

for (const file of readdirSync(distDir).filter(name => name.endsWith('.d.ts'))) {
  const filePath = resolve(distDir, file)
  const source = readFileSync(filePath, 'utf8')
  const rewritten = source.replace(/(from\s+["']\.\/[^"']+)\.ts(["'])/g, '$1.js$2')
  if (rewritten !== source) {
    writeFileSync(filePath, rewritten)
  }
}

for (const name of entrypoints) {
  for (const ext of ['.js', '.d.ts']) {
    const output = resolve(distDir, `${name}${ext}`)
    if (!existsSync(output)) {
      throw new Error(`Expected built SDK artifact is missing: dist/${name}${ext}`)
    }
  }
}
