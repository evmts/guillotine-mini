// Holds skills/guillotine-mini/SKILL.md to the SDK and the WASM it describes.
//
// Run after `zig build wasm wasm-modular`:  node --test test/skill.test.mjs
// Every code block in the skill is a file in examples/skill/. This test runs each
// file and compares what it prints with the file's `// =>` comments.
// SKILL_RUNNER=bun runs the TypeScript examples under Bun instead of Node.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const root = new URL('../', import.meta.url)
const read = path => readFileSync(new URL(path, root), 'utf8')
const skill = read('skills/guillotine-mini/SKILL.md')
const readme = read('README.md')
const pkg = JSON.parse(read('package.json'))
const examples = readdirSync(new URL('examples/skill/', root)).filter(name => /\.(ts|mjs)$/.test(name)).sort()
const blocks = [...skill.matchAll(/^```(ts|js)\n([\s\S]*?)^```$/gm)].map(match => match[2])
const prose = skill.replace(/^```[\s\S]*?^```$/gm, '')

/** The lines an example must print: the text after each `// =>`. */
const expected = source => [...source.matchAll(/\/\/ => (.*)$/gm)].map(match => match[1])

// A parent that sets FORCE_COLOR (nx, turbo, some CI) makes Node and Bun colour
// what console.log prints for bigints, booleans and objects. Node also warns on
// stderr when NO_COLOR is set beside FORCE_COLOR, so examples get FORCE_COLOR=0 alone.
const plainEnv = Object.fromEntries(
  Object.entries({ ...process.env, FORCE_COLOR: '0' }).filter(([key]) => key !== 'NO_COLOR' && key !== 'NODE_DISABLE_COLORS'),
)

function run(name) {
  // node:wasi is a Node API, so the raw ABI example always runs under Node.
  const runner = name.endsWith('.mjs') ? process.execPath : (process.env.SKILL_RUNNER ?? process.execPath)
  const result = spawnSync(runner, [`examples/skill/${name}`], { cwd: fileURLToPath(root), encoding: 'utf8', env: plainEnv })
  assert.equal(result.status, 0, `${name} exited ${result.status}\n${result.stderr}`)
  return result.stdout.trimEnd().split('\n')
}

test('the WASM artifacts and built SDK the examples load exist', () => {
  assert.ok(existsSync(new URL('dist/index.js', root)), 'dist/index.js is missing: run bun run build:sdk')
  for (const file of ['guillotine_mini.wasm', 'guillotine_mini_core.wasm', 'precompile-02.wasm']) {
    assert.ok(existsSync(new URL(`zig-out/bin/${file}`, root)), `zig-out/bin/${file} is missing: run zig build wasm wasm-modular`)
  }
})

test('the skill has the frontmatter the skills CLI requires', () => {
  const frontmatter = skill.match(/^---\n([\s\S]*?)\n---\n/)?.[1] ?? ''
  assert.match(frontmatter, /^name: guillotine-mini$/m)
  const description = frontmatter.match(/^description: (.+)$/m)?.[1] ?? ''
  assert.ok(description.length >= 80 && description.length <= 1024, `description is ${description.length} characters`)
})

test('every code block in the skill is a file in examples/skill, and every file is in the skill', () => {
  assert.ok(examples.length >= 7, `found ${examples.length} examples`)
  const sources = examples.map(name => read(`examples/skill/${name}`))
  for (const [index, name] of examples.entries()) {
    assert.ok(blocks.includes(sources[index]), `SKILL.md has no block equal to examples/skill/${name}`)
  }
  for (const block of blocks) {
    assert.ok(sources.includes(block), `SKILL.md has a block that is not a file in examples/skill:\n${block.slice(0, 120)}`)
  }
})

for (const name of examples) {
  test(`examples/skill/${name} prints what its comments say`, () => {
    const want = expected(read(`examples/skill/${name}`))
    assert.ok(want.length >= 2, `${name} states ${want.length} expected lines`)
    assert.deepEqual(run(name), want)
  })
}

test('every method, option and export the docs name exists in the SDK', async () => {
  const sdk = await import('../ts/index.ts')
  const evmSource = read('ts/evm.ts')
  for (const [file, text] of [['SKILL.md', skill], ['README.md', readme]]) {
    for (const [, method] of text.matchAll(/\bevm\.([A-Za-z]+)\(/g)) {
      assert.equal(typeof sdk.GuillotineEvm.prototype[method], 'function', `${file} calls evm.${method}(), which GuillotineEvm lacks`)
    }
    for (const [, names] of text.matchAll(/import \{([^}]+)\} from "@tevm\/guillotine-mini"/g)) {
      for (const name of names.split(',').map(part => part.trim()).filter(part => part && !part.startsWith('type '))) {
        assert.ok(name in sdk, `${file} imports ${name}, which @tevm/guillotine-mini does not export`)
      }
    }
  }
  /** Field names of an interface declared in ts/evm.ts. */
  const fields = name => {
    const body = evmSource.match(new RegExp(`export interface ${name} \\{([^}]*)\\}`))?.[1]
    assert.ok(body, `ts/evm.ts declares no interface ${name}`)
    return [...body.matchAll(/readonly (\w+)\??:/g)].map(match => match[1])
  }
  const methods = Object.getOwnPropertyNames(sdk.GuillotineEvm.prototype)
  // Each prose sentence that lists names, with the declarations those names must come from.
  const lists = [
    [/^`callSync` and `call` take/, [...methods, ...fields('CallOptions'), ...fields('CreateEvmOptions')]],
    [/^The result has/, fields('CallResult')],
    [/^Setters:/, methods],
    [/^`trace` takes/, [...methods, ...fields('TraceOptions'), ...fields('CallTraceOptions')]],
  ]
  for (const [start, known] of lists) {
    const line = prose.split('\n').find(text => start.test(text))
    assert.ok(line, `SKILL.md has no line matching ${start}`)
    const names = [...line.matchAll(/`([A-Za-z]+)`/g)].map(match => match[1])
    assert.ok(names.length >= 4, `${start} lists ${names.length} names`)
    for (const name of names) assert.ok(known.includes(name), `SKILL.md names ${name}, which ts/evm.ts does not declare there`)
  }
})

test('the package exports the WASM paths the skill names', () => {
  for (const [, subpath] of prose.matchAll(/`@tevm\/guillotine-mini\/(wasm[^`]*)`/g)) {
    const key = `./${subpath}`
    const target = pkg.exports[key] ?? (subpath.startsWith('wasm/') ? pkg.exports['./wasm/*']?.replace('*', subpath.slice(5)) : undefined)
    assert.ok(target, `package.json exports no ${key}`)
    assert.ok(existsSync(new URL(target, root)), `${key} points at ${target}, which is not built`)
  }
})

test('the package, the docs site and the README carry the skill', () => {
  assert.ok(pkg.files.includes('skills/guillotine-mini/SKILL.md'), 'package.json files lacks the skill')
  assert.equal(read('docs/public/SKILL.md'), skill, 'docs/public/SKILL.md differs from the skill: copy the skill over it')
  assert.ok(readme.includes('npx skills add evmts/guillotine-mini --skill guillotine-mini'), 'README lacks the install line')
  assert.ok(readme.includes('skills/guillotine-mini/SKILL.md'), 'README does not link the skill')
  assert.ok(readme.includes(read('examples/skill/run-bytecode.ts')), 'the README TypeScript example differs from examples/skill/run-bytecode.ts')
})
