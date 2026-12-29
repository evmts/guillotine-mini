---
name: guillotine-mini
description: Run EVM bytecode in-process with @tevm/guillotine-mini, a WebAssembly EVM with a TypeScript SDK. Use it to execute bytecode offline, read output, gas, logs and storage, trace opcodes, decode reverts, or load precompiles separately. Covers npm 0.3.0+, Node and Bun SDK usage, the raw WASM C ABI, and local checkouts.
---

# Guillotine Mini

`@tevm/guillotine-mini` is an Ethereum Virtual Machine compiled to WebAssembly, with a zero-dependency TypeScript SDK. It runs bytecode inside your process: no node, no RPC, no accounts, no network.

Use it to answer "what does this bytecode return, and what does it cost?" Use [Tevm](https://tevm.sh) or [ZEVM](https://zevm.sh) when you need blocks, transactions, a mempool or JSON-RPC.

Every code block below is a file in [`examples/skill/`](https://github.com/evmts/guillotine-mini/tree/main/examples/skill). [`test/skill.test.mjs`](https://github.com/evmts/guillotine-mini/blob/main/test/skill.test.mjs) runs each one and compares what it prints with its `// =>` comments.

## Install

```sh
bun add @tevm/guillotine-mini     # or: npm install @tevm/guillotine-mini
```

The package ships compiled ES modules (`dist/*.js`), TypeScript declarations (`dist/*.d.ts`), and prebuilt WASM (`0.3.0+`):

| Runtime | `import "@tevm/guillotine-mini"` | What to do |
| --- | --- | --- |
| Node 22+, Bun, Deno, or a bundler | works | Import it directly. |
| Node without the SDK (raw C ABI) | uses `node:wasi` directly | Load `@tevm/guillotine-mini/wasm` and call the WASM C ABI ([below](#plain-node-the-wasm-c-abi)). |
| A checkout of the repository | works in Node 24+ and Bun | `zig build wasm wasm-modular && bun run build:sdk`, then `node examples/skill/run-bytecode.ts` or `bun examples/skill/run-bytecode.ts`. |

The examples use `using`, which needs Bun, Node 24 or a bundler. Elsewhere call `evm.dispose()` in a `finally` block.

## Load the WASM

`createEvm` needs the WASM. The package exports the files:

| Export | File | Holds |
| --- | --- | --- |
| `@tevm/guillotine-mini/wasm` | `guillotine_mini.wasm`, 595 kB | The EVM with every precompile linked in. Start here. |
| `@tevm/guillotine-mini/wasm/core` | `guillotine_mini_core.wasm`, 235 kB | The EVM with no precompile. |
| `@tevm/guillotine-mini/wasm/precompile-02.wasm` | one file per precompile | `01` to `11` and `100`. |

`wasm` accepts bytes, a `WebAssembly.Module`, a `Response`, a `URL` or a URL string. In a browser or a Worker pass `await fetch(url)` for a URL where you serve the file.

## Run bytecode

```ts
import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

// The package ships the WASM. Resolve it from the package and pass the bytes.
const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm, hardfork: "osaka" });

// PUSH1 42, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
const result = evm.callSync({ bytecode: "0x602a5f5260205ff3", gas: 100_000n });
console.log(result.success); // => true
console.log(BigInt(result.outputHex)); // => 42n
console.log(result.gasUsed, result.gasRemaining); // => 16n 99984n
```

`callSync` and `call` take `bytecode`, `to`, `caller`, `origin`, `value`, `data`, `gas`, `gasPrice`, `accessList` and `blobHashes`. All are optional. `gas` defaults to 1,000,000. `to` defaults to `0x…0200`. `hardfork` defaults to `"osaka"`.

The result has `success`, `output`, `outputHex`, `gasUsed`, `gasRemaining`, `gasRefund`, `logs` and `storageChanges`.

## Accounts, storage and logs

Give an address code, storage, a balance or a nonce, then call it by `to`. Without `bytecode`, the call runs the code stored at `to`.

```ts
import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm });

// A counter: add 1 to slot 0, emit LOG1 with topic 7, return the new value.
const counter = "0x5f5460010180600055600052600760205fa160205ff3";
const address = "0x0000000000000000000000000000000000001000";
evm.setCode(address, counter);
evm.setStorage(address, 0n, 41n);

const first = evm.callSync({ to: address });
console.log(BigInt(first.outputHex), first.gasUsed); // => 42n 6042n
console.log(first.logs.length, BigInt(first.logs[0]?.topics[0] ?? "0x0")); // => 1 7n
console.log(first.storageChanges.length, evm.getStorage(address, 0n)); // => 1 42n

// State stays on the instance, so the next call reads 42 from slot 0.
const second = evm.callSync({ to: address });
console.log(BigInt(second.outputHex)); // => 43n
```

Setters: `setCode`, `setStorage`, `setBalance`, `setNonce`, `setBlockContext` (chain ID, block number, timestamp, base fee and the rest), `setOrigin`, `setGasPrice`, `setAccessList`, `setBlobHashes`. `getStorage` reads a slot.

## Trace

```ts
import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm });

// PUSH1 1, PUSH1 2, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
const add = "0x600160020160005260206000f3";

// EIP-3155 steps, one object per opcode, plus the summary line.
const { steps, summary } = await evm.trace({ bytecode: add });
console.log(steps.map((step) => step.opName).join(" ")); // => PUSH1 PUSH1 ADD PUSH1 MSTORE PUSH1 PUSH1 RETURN
console.log(steps[2]?.pc, steps[2]?.gasCost); // => 4 0x3
console.log(summary?.gasUsed, summary?.pass); // => 0x18 true

// Gas per opcode in folded-stack form. `svg` holds the same data as a flamegraph.
const { folded, svg } = await evm.flamegraphSvg({ bytecode: add });
console.log(folded.trim().split("\n").map((line) => line.split(";")[1]).join(", ")); // => ADD 3, MSTORE 6, PUSH1 15
console.log(svg.startsWith("<svg")); // => true

// A parent that CALLs a child. The child reads its slot 1.
const child = "0x0000000000000000000000000000000000002000";
evm.setCode(child, "0x6001545000"); // PUSH1 1, SLOAD, POP, STOP
const parent = "0x5f5f5f5f5f61200061fffff15000";

// Geth callTracer frame for the call tree.
const { callFrame } = await evm.callTrace({ bytecode: parent });
const calls = callFrame?.calls as ReadonlyArray<{ type: string; to: string }>;
console.log(callFrame?.type, calls.length, calls[0]?.to); // => CALL 1 0x0000000000000000000000000000000000002000

// EIP-2930 access list for the same call.
const { accessList } = await evm.createAccessList({ bytecode: parent });
console.log(accessList[0]?.address, accessList[0]?.storageKeys.map(BigInt)); // => 0x0000000000000000000000000000000000002000 [ 1n ]
```

`trace` takes `enableMemory`, `disableStack`, `disableStorage` and `enableReturnData`. `callTrace` takes `onlyTopCall` and `withLog`.

## Reverts and failures

```ts
import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm });

// ABI encoding of Error("boom").
const word = (value: number) => value.toString(16).padStart(64, "0");
const boom = `0x08c379a0${word(32)}${word(4)}${"626f6f6d".padEnd(64, "0")}` as const;

// CALLDATACOPY the calldata into memory, then REVERT with it.
const reverted = evm.callSync({ bytecode: "0x365f5f37365ffd", data: boom });
console.log(reverted.success, reverted.gasUsed); // => false 37n
const decoded = evm.decodeRevert();
console.log(decoded?.kind, decoded?.reason); // => error boom

// A failed call never throws. Out of gas uses all the gas and returns no output.
const outOfGas = evm.callSync({ bytecode: "0x602a5f5260205ff3", gas: 5n });
console.log(outOfGas.success, outOfGas.gasRemaining, outOfGas.outputHex); // => false 0n 0x

// decodeRevert also decodes bytes you already hold: Panic(0x12) is division by zero.
const panic = evm.decodeRevert(`0x4e487b71${word(0x12)}`);
console.log(panic?.kind, panic?.panicCode); // => panic 18
```

## Load precompiles separately

The 595 kB file suits most uses. Where size matters, load the 235 kB core and only the precompiles you call.

```ts
import { readFileSync } from "node:fs";
import { createEvm, precompileFileName } from "@tevm/guillotine-mini";

const load = (specifier: string) => readFileSync(new URL(import.meta.resolve(specifier)));

// The core has no precompile linked in. Load only the ones you call.
const core = load("@tevm/guillotine-mini/wasm/core");
const sha256 = load(`@tevm/guillotine-mini/wasm/${precompileFileName(0x02)}`);
console.log(precompileFileName(0x02), precompileFileName(0x100)); // => precompile-02.wasm precompile-100.wasm

using evm = await createEvm({ wasm: core, precompiles: [sha256] });

// SHA-256 of "abc" through precompile 0x02.
const digest = evm.callSync({ to: "0x0000000000000000000000000000000000000002", data: "0x616263" });
console.log(digest.outputHex); // => 0xba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
console.log(digest.gasUsed); // => 72n

// Calling a precompile that was not loaded throws.
try {
  evm.callSync({ to: "0x0000000000000000000000000000000000000003", data: "0x00" });
} catch (error) {
  console.log((error as Error).message); // => Missing WASM precompile 0x3
}
```

## Supply state on demand

A `stateProvider` answers storage, balance, code and nonce reads the first time the EVM needs them. Use `await evm.call(…)` with a provider. `callSync` cannot wait for one: a call that needs state it has not fetched returns `success: false`.

```ts
import { readFileSync } from "node:fs";
import { createEvm, type StateProvider } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));

// Answer state reads from memory. Nothing here touches the network.
const reads: string[] = [];
const stateProvider: StateProvider = {
  async getStorageAt(address, slot) {
    reads.push(`${address} slot ${BigInt(slot)}`);
    return `0x${"2a".padStart(64, "0")}`;
  },
  getBalance: async () => 0n,
  getCode: async () => new Uint8Array(0),
  getTransactionCount: async () => 0n,
};

using evm = await createEvm({ wasm, stateProvider });

// PUSH0, SLOAD, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN.
// The EVM pauses at SLOAD, asks the provider for slot 0, then resumes.
const result = await evm.call({ bytecode: "0x5f545f5260205ff3" });
console.log(BigInt(result.outputHex)); // => 42n
console.log(reads.join()); // => 0x0000000000000000000000000000000000000200 slot 0
```

`createEvm({ wasm, rpcUrl })` builds the same provider over JSON-RPC. That sends requests to the URL you give it. Everything else in this skill stays offline.

## Plain Node: the WASM C ABI

To call the exported C functions directly without the SDK wrapper (for minimal overhead or custom hosts), Node can load the WASM with `node:wasi`. This file runs with `node file.mjs` after `npm install @tevm/guillotine-mini`:

```js
import { readFile } from "node:fs/promises";
import { WASI } from "node:wasi";

// Node resolves the WASM path without loading the TypeScript entry point.
const bytes = await readFile(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
const wasi = new WASI({ version: "preview1" });
const { instance } = await WebAssembly.instantiate(bytes, {
  wasi_snapshot_preview1: wasi.wasiImport,
  // Returning 0 selects the built-in opcode and precompile implementations.
  env: { js_opcode_callback: () => 0, js_precompile_callback: () => 0 },
});
wasi.initialize(instance);
const api = instance.exports;

const buffers = [];
function alloc(data) {
  const pointer = api.evm_alloc(data.length);
  if (!pointer) throw new Error("evm_alloc failed");
  // Take a fresh view after every allocation: memory growth detaches old views.
  new Uint8Array(api.memory.buffer, pointer, data.length).set(data);
  buffers.push([pointer, data.length]);
  return pointer;
}

let handle = 0;
try {
  const fork = new TextEncoder().encode("osaka");
  handle = api.evm_create(alloc(fork), fork.length, 0);
  if (!handle) throw new Error("evm_create failed");

  const address = new Uint8Array(20);
  address[18] = 0x10; // 0x1000. On Osaka 0x0100 is the P256VERIFY precompile.
  const to = alloc(address);
  const zero = alloc(new Uint8Array(32));

  // PUSH1 42, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
  const code = Uint8Array.from([0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3]);
  if (!api.evm_set_bytecode(handle, alloc(code), code.length)) throw new Error("evm_set_bytecode failed");
  // Arguments: handle, gas, caller, address, value, calldata pointer, calldata length.
  if (!api.evm_set_execution_context(handle, 100_000n, to, to, zero, zero, 0)) {
    throw new Error("evm_set_execution_context failed");
  }

  console.log(api.evm_execute(handle) === 1); // => true
  const length = api.evm_get_output_len(handle);
  const output = alloc(new Uint8Array(length));
  api.evm_get_output(handle, output, length);
  console.log(length, new Uint8Array(api.memory.buffer, output, length)[31]); // => 32 42
  console.log(api.evm_get_gas_used(handle)); // => 16n
} finally {
  if (handle) api.evm_destroy(handle);
  for (const [pointer, length] of buffers.reverse()) api.evm_free(pointer, length);
}
```

`include/guillotine_mini.h` in the package declares every exported function.

## Pitfalls

- A failed call returns `success: false`. It does not throw. Check `success` before you read `output`.
- `0x0000…0100` is the P256VERIFY precompile on Osaka. Put your own code at another address, such as `0x…1000`.
- Opcodes follow the hardfork. `PUSH0` (`0x5f`) fails before `"shanghai"`. An unknown hardfork name makes `createEvm` throw.
- One instance keeps its accounts and storage between calls. Create a new one for a clean state.
- A disposed instance throws `GuillotineEvm instance has been disposed` on any call.

## Other languages

The same EVM is a Zig package, a C99 static library and an EVMC 12 shared library. See the [README](https://github.com/evmts/guillotine-mini#quick-start) and [mini.tevm.sh](https://mini.tevm.sh).

## No MCP server

Guillotine Mini has no MCP server. It is a library that runs in your process, so call it from code as shown above. The `.mcp.json` in the repository is the maintainers' project server (issues, pull requests, docs), not an EVM.
