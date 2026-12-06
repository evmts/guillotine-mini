import assert from 'node:assert/strict'
import { stat } from 'node:fs/promises'
import { basename } from 'node:path'

// Raw shipped bytes, before HTTP transfer compression.
const budgets = new Map([
  // 51 C ABI exports (incl. SVG/folded flamegraphs + revert decoder) + Frontier..Amsterdam EIPs.
  ['guillotine_mini_core.wasm', 185_000],
  // Monolithic WASI reactor with pure-Zig crypto + libblst BLS12-381 & EIP-4844 KZG.
  ['guillotine_mini.wasm', 435_000],
  // Per-address ceilings keep the lightweight contracts independently small.
  ['precompile-01.wasm', 50_000],
  ['precompile-02.wasm', 10_000],
  ['precompile-03.wasm', 4_500],
  ['precompile-04.wasm', 3_000],
  ['precompile-05.wasm', 27_000],
  ['precompile-06.wasm', 24_000],
  ['precompile-07.wasm', 32_000],
  ['precompile-08.wasm', 56_000],
  ['precompile-09.wasm', 4_500],
  // Real EIP-4844 KZG point evaluation over libblst with canonical 96-byte [tau]_2.
  ['precompile-0a.wasm', 38_000],
  ['precompile-0b.wasm', 12_000],
  ['precompile-0c.wasm', 26_000],
  ['precompile-0d.wasm', 13_000],
  ['precompile-0e.wasm', 28_000],
  ['precompile-0f.wasm', 23_000],
  ['precompile-10.wasm', 17_000],
  ['precompile-11.wasm', 19_000],
  ['precompile-100.wasm', 40_000],
])

for (const path of process.argv.slice(2)) {
  const name = basename(path)
  const budget = budgets.get(name)
  assert.ok(budget, `No WASM size budget for ${name}`)
  const { size } = await stat(path)
  assert.ok(size > 0 && size <= budget, `${name} is ${size} bytes (budget ${budget} bytes)`)
  budgets.delete(name)
  console.log(`${name}: ${size} / ${budget} bytes`)
}
assert.deepEqual([...budgets.keys()], [], 'Missing WASM artifacts in size check')
