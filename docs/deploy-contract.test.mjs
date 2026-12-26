// Offline docs deploy contract. Run from the repo root: node --test docs/deploy-contract.test.mjs
// The deploy job runs the Vercel CLI from the repo root and the Vercel project's Root Directory
// is "docs", so the CLI applies docs/vercel.json and resolves its paths under docs/. Running the
// CLI from docs/ instead would resolve docs/docs. Vocs writes static output to
// `<outDir>/public` (vocs/src/internal/vite-plugins.ts), and outDir defaults to "dist".
import assert from 'node:assert/strict'
import { existsSync, readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const docs = dirname(fileURLToPath(import.meta.url))
const root = join(docs, '..')
const read = (p) => readFileSync(join(root, p), 'utf8')

const vercel = JSON.parse(read('docs/vercel.json'))
const pkg = JSON.parse(read('docs/package.json'))

test('docs site is built by Vocs, not another generator', () => {
  assert.equal(pkg.scripts.build, 'vocs build && node stage-playground.mjs')
  assert.ok(pkg.devDependencies.vocs, 'vocs must be a docs devDependency')
  for (const f of ['astro.config.mjs', 'astro.config.ts', 'astro.config.js']) {
    assert.ok(!existsSync(join(docs, f)), `unexpected ${f}: update vercel.json outputDirectory`)
  }
})

test('vercel.json output matches the Vocs output directory', () => {
  const config = read('docs/vocs.config.ts')
  const outDir = /outDir:\s*['"]([^'"]+)['"]/.exec(config)?.[1] ?? 'dist'
  assert.equal(vercel.outputDirectory, `${outDir}/public`)
  assert.equal(vercel.framework, null)
})

test('vercel.json install and build match the CI-verified docs build', () => {
  const workflow = read('.github/workflows/docs.yml')
  assert.equal(vercel.buildCommand, 'npm run build')
  assert.equal(vercel.installCommand, 'npm ci')
  assert.ok(existsSync(join(docs, 'package-lock.json')), 'npm ci needs docs/package-lock.json')
  assert.match(workflow, /working-directory: docs\s+run: npm ci/)
  assert.match(workflow, /working-directory: docs\s+run: npm run build/)
  assert.match(workflow, new RegExp(`path: docs/${vercel.outputDirectory}\\n`))
  assert.match(workflow, new RegExp(`test -s docs/${vercel.outputDirectory}/llms.txt`))
})

test('deploy job runs the Vercel CLI from the repo root with Root Directory docs', () => {
  const workflow = read('.github/workflows/docs.yml')
  const deploy = workflow.slice(workflow.indexOf('\n  deploy:'))
  assert.ok(deploy.length > 1, 'docs.yml must define a deploy job')
  // A docs/ working directory plus Root Directory "docs" would make the CLI look in docs/docs.
  assert.doesNotMatch(deploy, /working-directory:\s*docs/)
  assert.ok(!vercel.outputDirectory.startsWith('docs/'), 'outputDirectory is relative to Root Directory docs')
  assert.match(deploy, /vercel@latest pull --yes --environment=production/)
  assert.match(deploy, /vercel@latest build --prod/)
  assert.match(deploy, /vercel@latest deploy --prebuilt --prod/)
})

test('deploy stages the build artifact into docs/public before the Vercel rebuild', () => {
  const workflow = read('.github/workflows/docs.yml')
  const deploy = workflow.slice(workflow.indexOf('\n  deploy:'))
  assert.match(deploy, /name: docs-dist\s+path: docs\/public-staging/)
  for (const asset of ['wasm/guillotine_mini.wasm', 'audit/index.html', 'audit/report.json']) {
    assert.ok(
      deploy.includes(`cp docs/public-staging/${asset} docs/public/${asset}`),
      `deploy must stage ${asset} into docs/public`,
    )
    assert.ok(
      workflow.includes(`test -s docs/${vercel.outputDirectory}/${asset}`),
      `build must verify ${asset} in docs/${vercel.outputDirectory}`,
    )
  }
  assert.match(deploy, /rm -rf docs\/public-staging/)
})

test('direct Vercel builds install the exact released playground reactor', () => {
  const name = '@tevm/guillotine-mini'
  const locked = JSON.parse(read('docs/package-lock.json')).packages['node_modules/' + name]
  assert.match(pkg.devDependencies[name], /^\d+\.\d+\.\d+$/)
  assert.equal(locked.version, pkg.devDependencies[name])
  assert.ok(locked.integrity)
  assert.ok(existsSync(join(docs, 'stage-playground.mjs')))
})
