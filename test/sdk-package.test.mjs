// Verifies the packed `@tevm/guillotine-mini` tarball in an isolated Node.js and
// TypeScript (`moduleResolution: "NodeNext"`, no `allowImportingTsExtensions`) consumer.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { packFilename } from '../scripts/npm-pack-filename.mjs'

const root = fileURLToPath(new URL('../', import.meta.url))
const pkg = JSON.parse(readFileSync(resolve(root, 'package.json'), 'utf8'))

function runOrThrow(command, args, cwd) {
  const result = spawnSync(command, args, { cwd, encoding: 'utf8' })
  assert.equal(
    result.status,
    0,
    `${command} ${args.join(' ')} failed (exit ${result.status}):\n${result.stdout}\n${result.stderr}`,
  )
  return result.stdout
}

test('npm pack accepts one matching tarball in npm 11 and npm 12 output', () => {
  const filename = 'tevm-guillotine-mini-' + pkg.version + '.tgz'
  assert.equal(packFilename(JSON.stringify([{ filename }])), filename)
  assert.equal(packFilename(JSON.stringify({ [pkg.name]: { filename } })), filename)
  for (const invalid of [[], {}, [{ filename }, { filename }], { a: { filename }, b: { filename } },
    [{}], [{ filename: '../' + filename }], [{ filename: 'other.tgz' }]]) {
    assert.throws(() => packFilename(JSON.stringify(invalid)))
  }
})

test('packed npm tarball imports in Node and typechecks cleanly under NodeNext tsc', () => {
  const workDir = mkdtempSync(join(tmpdir(), 'guillotine-mini-pkg-'))
  try {
    const packOut = runOrThrow('npm', ['pack', '--json', '--pack-destination', workDir], root)
    const tarball = resolve(workDir, packFilename(packOut))

    const consumerDir = join(workDir, 'consumer')
    runOrThrow('mkdir', ['-p', consumerDir], workDir)
    writeFileSync(
      join(consumerDir, 'package.json'),
      JSON.stringify({ name: 'consumer', private: true, type: 'module' }, null, 2),
    )
    runOrThrow('npm', ['install', '--ignore-scripts', '--no-audit', '--no-fund', tarball], consumerDir)

    const hasWasm = existsSync(resolve(root, 'zig-out/bin/guillotine_mini.wasm'))
    writeFileSync(
      join(consumerDir, 'check.mjs'),
      `import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createEvm, GuillotineEvm, SDK_VERSION } from '@tevm/guillotine-mini';

assert.equal(SDK_VERSION, ${JSON.stringify(pkg.version)});
assert.equal(typeof createEvm, 'function');
assert.equal(typeof GuillotineEvm, 'function');

for (const subpath of ['evm', 'abi', 'wasi-shim', 'precompiles', 'fork']) {
  const mod = await import(\`@tevm/guillotine-mini/\${subpath}\`);
  assert.ok(Object.keys(mod).length > 0, \`@tevm/guillotine-mini/\${subpath} has exports\`);
}

if (${JSON.stringify(hasWasm)}) {
  const wasm = await readFile(new URL(import.meta.resolve('@tevm/guillotine-mini/wasm')));
  const evm = await createEvm({ wasm, hardfork: 'osaka' });
  try {
    const res = evm.callSync({ bytecode: '0x602a5f5260205ff3', gas: 100_000n });
    assert.equal(res.success, true);
    assert.equal(BigInt(res.outputHex), 42n);
    assert.equal(res.gasUsed, 16n);
  } finally {
    evm.dispose();
  }
}
`,
    )
    runOrThrow(process.execPath, ['check.mjs'], consumerDir)

    writeFileSync(
      join(consumerDir, 'check-types.ts'),
      `import { createEvm, type CallResult, type CreateEvmOptions, SDK_VERSION } from '@tevm/guillotine-mini';
import { GuillotineEvm } from '@tevm/guillotine-mini/evm';
import { bytesToHex, hexToBytes } from '@tevm/guillotine-mini/abi';
import { createWasiShim } from '@tevm/guillotine-mini/wasi-shim';
import { instantiatePrecompiles } from '@tevm/guillotine-mini/precompiles';
import { createJsonRpcProvider } from '@tevm/guillotine-mini/fork';

export const version: string = SDK_VERSION;
export type Verify = [
  typeof createEvm,
  typeof GuillotineEvm,
  typeof bytesToHex,
  typeof hexToBytes,
  typeof createWasiShim,
  typeof instantiatePrecompiles,
  typeof createJsonRpcProvider,
  CallResult,
  CreateEvmOptions,
];
`,
    )
    writeFileSync(
      join(consumerDir, 'tsconfig.json'),
      JSON.stringify(
        {
          compilerOptions: {
            target: 'ES2022',
            lib: ['ES2022', 'ESNext.Disposable', 'DOM'],
            module: 'NodeNext',
            moduleResolution: 'NodeNext',
            strict: true,
            noEmit: true,
            skipLibCheck: false,
          },
          include: ['check-types.ts'],
        },
        null,
        2,
      ),
    )

    const localTsc = resolve(root, 'node_modules/.bin/tsc')
    if (existsSync(localTsc)) {
      runOrThrow(localTsc, ['-p', 'tsconfig.json'], consumerDir)
    } else {
      runOrThrow(process.env.BUN ?? 'bun', ['x', 'tsc', '-p', 'tsconfig.json'], consumerDir)
    }
  } finally {
    rmSync(workDir, { recursive: true, force: true })
  }
})
