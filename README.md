<div align="center">
  <h1>
    Guillotine Mini
    <br/>
    <sub>Minimal, formally verified, universal EVM in Zig, C, EVMC, and WebAssembly.</sub>
  </h1>
  <p>
    <a href="https://github.com/evmts/guillotine-mini">
      <img src="https://img.shields.io/badge/zig-0.17.1-orange.svg" alt="zig version" />
    </a>
    <a href="https://github.com/evmts/guillotine-mini/actions/workflows/ci.yml">
      <img src="https://github.com/evmts/guillotine-mini/actions/workflows/ci.yml/badge.svg" alt="CI" />
    </a>
    <a href="https://github.com/evmts/guillotine-mini/actions/workflows/wasm.yml">
      <img src="https://github.com/evmts/guillotine-mini/actions/workflows/wasm.yml/badge.svg" alt="WASM" />
    </a>
    <a href="https://mini.tevm.sh/play">
      <img src="https://img.shields.io/badge/playground-mini.tevm.sh%2Fplay-0085ff.svg" alt="Live WASM Playground" />
    </a>
  </p>
</div>

**Guillotine Mini** is the embeddable, specification-first Ethereum Virtual Machine in the [Tevm](https://tevm.sh) stack — built to be the **"SQLite of EVMs"**: tiny, self-contained, auditable, formally verified in Lean 4, and runnable natively from Zig, C, EVMC ABI 12 hosts, Node, Bun, Deno, browsers, and Cloudflare Workers.

- **100.00% official EEST conformance (`Frontier` → `Osaka`)**: **66,652 / 66,652** official `ethereum/execution-spec-tests` (`tests@v21.0.3`) state tests passing in ~18.5 s (`zig build eest-runner`), gated on every push in CI.
- **Glamsterdam (Amsterdam) & Hegotá (Bogotá) ready**: Implements Glamsterdam EIPs (`EIP-7708`, `EIP-7843`, `EIP-7928`, `EIP-7954`, `EIP-8024`, `EIP-8037`, `EIP-8038`, `EIP-8246`) plus **Bogotá EIP-8141 Frame Transaction opcodes (`0xAA`, `0xB0`–`0xB5`)** and opt-in PQ precompiles (`0x0203` negacyclic `NTT`, `0x0204` `LeanSphincs` V2 128-bit) — see [docs/src/pages/guides/post-quantum.mdx](docs/src/pages/guides/post-quantum.mdx).
- **275 machine-checked Lean 4 theorems, 0 `sorry`**: Executable Lean 4 EVM specification (`spec/lean/`) covering word arithmetic, JUMPDEST validity, multi-frame checkpoint/rollback isolation, Glamsterdam EIP-8037 2D gas, and Bogotá EIP-8141 Frame Transactions, verified against the Zig EVM across **114,897 differential vectors** (`0 mismatches`).
- **92.8 KiB gzipped modular WASM core**: Pure-JS ~1 KB WASI Preview 1 shim (works identically in browsers, Cloudflare Workers, Deno, Bun, and Node 22+), **51 C/WASM ABI exports** including live SVG/folded gas flamegraphs and ABI revert decoding.
- **Zero-friction install**: Standalone `zig fetch --save` (URL+hash pinned Voltaire — no sibling `../voltaire` checkout needed), zero-dep `@tevm/guillotine-mini` TypeScript SDK, single-header C99 API (`include/guillotine_mini.h`), and drop-in EVMC ABI 12 shared library (`zig build evmc`).
- **Live Browser Debugger**: Try the real WASM EVM with time-travel EIP-3155 stepping, SVG gas flamegraphs, and mainnet RPC replay at **[mini.tevm.sh/play](https://mini.tevm.sh/play)**.

## Quick Start

### TypeScript / JavaScript

```bash
bun add @tevm/guillotine-mini     # or: npm install @tevm/guillotine-mini
```

Run this example with Node 24+ or Bun. It uses `using` to dispose of
the EVM when the block ends. On Node 22, assign the EVM to a `const`
and call `evm.dispose()` in a `finally` block.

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

The [example tests](test/skill.test.mjs) run the snippet above and
compare each line of output. The [package test](test/sdk-package.test.mjs)
installs the tarball in a separate project and checks the output and gas
against the packaged WASM.

`createEvm` also accepts a `WebAssembly.Module`, a `Response` or a URL, so a browser or a Cloudflare Worker passes `await fetch("/wasm/guillotine_mini.wasm")`. `await evm.flamegraphSvg({ bytecode })` returns an SVG gas flamegraph and `await evm.trace({ bytecode })` returns the EIP-3155 steps.

The package ships compiled ES modules (`dist/*.js`), TypeScript declarations (`dist/*.d.ts`), and prebuilt WASM, so Node 22+, Bun, Deno, browsers, and Cloudflare Workers import it directly. To call the WASM C ABI without the SDK, see [examples/skill/node-raw-abi.mjs](examples/skill/node-raw-abi.mjs).

See [examples/skill/](examples/skill/) for seven runnable examples (accounts and storage, tracing, reverts, modular precompiles, on-demand state), [ts/](ts/) for the zero-dependency SDK and [cloudflare/evm-worker.ts](cloudflare/evm-worker.ts) for the edge `eth_call` / `eth_estimateGas` / `debug_traceCall` Worker.

### Coding agents

```bash
npx skills add evmts/guillotine-mini --skill guillotine-mini
```

[skills/guillotine-mini/SKILL.md](skills/guillotine-mini/SKILL.md) teaches an agent to run bytecode with the TypeScript SDK: loading the WASM, calls, accounts and storage, traces, reverts, modular precompiles and the raw WASM C ABI path. `node --test test/skill.test.mjs` runs every example in it. The docs site serves the same file at [mini.tevm.sh/SKILL.md](https://mini.tevm.sh/SKILL.md), and npm releases after 0.2.1 include it.

Guillotine Mini has no MCP server. It is a library that runs inside the caller's process, so an agent calls it from code. The `.mcp.json` in this repository is the maintainers' Smithers project server.

### Zig Dependency (`zig fetch --save`)

Guillotine Mini pins `evmts/voltaire` by immutable revision and content hash in `build.zig.zon`, so any Zig `0.17.1` project can fetch it standalone with one command:

```bash
zig fetch --save https://github.com/evmts/guillotine-mini/archive/refs/tags/v0.2.1.tar.gz
```

```zig
// build.zig
const guillotine_dep = b.dependency("guillotine_mini", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("guillotine_mini", guillotine_dep.module("guillotine_mini"));
```

Voltaire's primitives, audited Rust crypto archive, and precompiles are wired transitively. See [examples/README.md](examples/README.md) for 10 runnable Zig examples verified against EIP-3155 reference traces.

### C99 & EVMC ABI 12 Shared Library

```bash
zig build native evmc -Doptimize=ReleaseFast
# Produces:
#   zig-out/lib/libguillotine_mini.a          (51-symbol C99 static library)
#   zig-out/lib/libguillotine_mini_evmc.{so,dylib}  (EVMC ABI 12 shared VM)
#   include/guillotine_mini.h                 (C99 / C++17 header)
```

Link directly with `#include "include/guillotine_mini.h"` or load `libguillotine_mini_evmc.{so,dylib}` in any EVMC v11/v12 host (`evmc run`, Reth, Erigon, Silkworm, Besu) via `evmc_create_guillotine_mini()`.

## Build From Source

Requirements: Zig `0.17.1`, Cargo/Rust (`1.99.0`), Binaryen `wasm-opt` (`132.0.0`, for WASM builds), Node 22+ or Bun 1.4+.

```bash
git clone https://github.com/evmts/guillotine-mini.git
cd guillotine-mini

zig build unit test-trace test-evmc   # Core Zig EVM, EIP-3155 traces, EVMC ABI 12
zig build examples && sh test/examples.sh
zig build native evmc                 # C static lib + EVMC ABI 12 shared lib
zig build wasm wasm-modular test-wasm-size test-wasm
bun test ./ts/                        # Universal TS/WASM SDK & Cloudflare Worker
```

## Official Conformance & Formal Verification

### Official EEST (`tests@v21.0.3`, 66,652 State Tests)

Run all 66,652 official Ethereum Execution Spec Tests across every mainnet hardfork from Frontier through Osaka with zero Python setup:

```bash
bash scripts/fetch-eest-fixtures.sh
zig build eest-runner -Doptimize=ReleaseFast -- \
  --dir "$(bash scripts/fetch-eest-fixtures.sh --print-dir)" \
  --exclude-fork amsterdam --json
```

| Hardfork | Passed | Failed | Total |
| --- | ---: | ---: | ---: |
| Frontier | 813 | 0 | 813 |
| Homestead | 883 | 0 | 883 |
| Tangerine Whistle | 881 | 0 | 881 |
| Spurious Dragon | 961 | 0 | 961 |
| Byzantium | 2,332 | 0 | 2,332 |
| Constantinople Fix | 2,525 | 0 | 2,525 |
| Istanbul | 2,652 | 0 | 2,652 |
| Berlin | 3,593 | 0 | 3,593 |
| London | 3,874 | 0 | 3,874 |
| Paris | 3,889 | 0 | 3,889 |
| Shanghai | 4,088 | 0 | 4,088 |
| Cancun | 11,578 | 0 | 11,578 |
| Prague | 13,919 | 0 | 13,919 |
| Osaka | 14,664 | 0 | 14,664 |
| **Total (Frontier → Osaka)** | **66,652** | **0** | **66,652 (100.00%)** |

Filter individual tests with `TEST_FILTER` regexes (`.*`, `(a|b)`, `[^...]`):

```bash
TEST_FILTER="(push0|mcopy)" zig build specs
```

### Lean 4 Formal Specification & Differential Oracle (`spec/lean/`)

The [Lean 4 reference specification](spec/lean/README.md) contains **275 machine-checked theorems** with **0 `sorry`** and **0 custom axioms**, covering:

- `EvmSpec/Theorems.lean` (67 theorems): 256-bit arithmetic, signed division, memory expansion, JUMPDEST bitmap soundness, EIP-2200/3529 SSTORE gas & refund bounds.
- `EvmSpec/MultiFrame.lean` (68 theorems): multi-frame call-tree checkpoints, revert rollback isolation, EIP-1153 transient storage, EIP-2929 warm-set rollback, EIP-161 RIPEMD-160 exception, EIP-6780 same-tx creation.
- `EvmSpec/AmsterdamGas.lean` (78 theorems): Glamsterdam EIP-8037 3-register LIFO state gas reservoir conservation, child spill/refund accounting, EIP-7825 execution cap, EIP-7954 64 KiB/128 KiB limits, EIP-8024 immediate encoding and EXCHANGE stack effects.
- `EvmSpec/Refinement.lean` (29 theorems): width-independent arithmetic the Zig code relies on (word alignment, memory expansion, EIP-150 cap, reduced `ADDMOD`, limb multiplication, `EXP` gas, EIP-3529 clear-refund telescoping), each with a hypothesis witness and pinned axiom audits.
- `EvmSpec/FrameTx.lean` (33 theorems): Bogotá EIP-8141 Frame Transaction `APPROVE` authority/monotonicity/payer soundness, EIP-8250 2D keyed nonce injectivity, `VERIFY` calldata privacy masking, and `TXPARAM*`/`FRAMEPARAM` bounds.

With Elan installed, verify 114,897 differential vectors against the Zig EVM:

```bash
LEAN_DIFF_SCALE=16 LEAN_DIFF_REQUIRE=1 zig build lean-diff -Doptimize=ReleaseFast
```

### Verification and safety gates

Every number below comes from Cloudflare container runs on 2026-12-06 (jobs `31dc994c2cb209084cd61165` and `51534abaf4693ed303ee4203`).

| Gate | Reproduce | Cloudflare result |
|---|---|---|
| Official state tests through Osaka | EEST command above | 66,652 passed, 0 failed, 0 skipped |
| Zig unit, trace, native and Lean-harness suites | `zig build unit test-trace test lean-diff-unit` | 1,420 passed, 1 intentional skip-reporting fixture |
| Lean specification | `cd spec/lean && lake build` | 275 theorems across 10 modules, 0 `sorry`, axiom sets of 12 theorems pinned with `#guard_msgs` |
| Zig and Lean differential execution | `LEAN_DIFF_SCALE=16 LEAN_DIFF_REQUIRE=1 zig build lean-diff -Doptimize=ReleaseFast` | 114,897 vectors, 0 mismatches |
| Pinned Z3 models | `python3 verify/smt/run_smt_suite.py --check` | 22 proofs over 23 pinned production spans: each has a satisfiable domain and no counterexample |
| SMT gate fails closed | `python3 verify/smt/run_smt_suite.py --self-test` | 29 mutations rejected (a changed byte in every pinned span, inventory drift, a false claim, vacuous hypotheses, a dropped query, a dropped claim) |
| [Memory ownership audit](MEMORY.md) | `zig build check-memory-audit` | 356 inventoried scopes match the registry. An added export failed the check. |
| Allocation-failure havoc fuzzing | `HAVOC_FUZZ_SCALE=8 zig build unit` | 768 programs, 14,694 injected allocation failures (sweep and one-shot), all failed closed with no leak |
| Threaded havoc parity | same command | 4 threads, 16,384 programs, 0 mismatches against the sequential oracle |
| Jump-destination analysis under allocation failure | `zig test src/bytecode.zig` | All 7 tests passed |
| Native benchmarks | `zig build bench-evm-core -Doptimize=ReleaseFast` | 10 workloads. Each run checks success, output and gas against the warm-up result and aborts on a mismatch. |
| WASM benchmarks | `node bench/wasm-compare.mjs` after `zig build wasm wasm-modular` | 9 timing series, each call checked against the expected output word |

The SMT proofs cover `SIGNEXTEND`, `BYTE`, `SHL`/`SHR`/`SAR`, `CLZ`, `EXP` byte length, reduced `ADDMOD`, limb multiplication and limb round-trips, stack push/pop/peek indices, memory word rounding, `memoryRange` casts, memory expansion monotonicity, the EIP-150 forwarding cap, EIP-2929 slot warmth, EIP-3529 refunds and refund-counter saturation, the EIP-4844 blob index, the EIP-7702 delegation designator, and the opcode mask. `verify/smt/model_pins.json` stores a SHA-256 of each modeled Zig span, so an edit to modeled code fails CI until the model is reviewed.

The havoc fuzzer found one defect, now fixed: a failed allocation inside a nested `CREATE` was reported as a failed child frame, so the transaction succeeded with 430 gas left instead of 27,942. [`src/oom_latch.zig`](src/oom_latch.zig) now rolls the transaction back with `OutOfMemory`.

Measured interleaved cold and warm timings from the same run (4-vCPU container, `ReleaseFast`):

| Native workload | Cold median / p95 / p99 / IQR (ns) | Warm median / p95 / p99 / IQR (ns) |
|---|---|---|
| Tight arithmetic loop (2K iterations), 50 pairs | 36,320 / 47,320 / 50,571 / 5,361 | 25,111 / 26,731 / 38,150 / 1,499 |
| `MSTORE` + `KECCAK256` loop, 30 pairs | 428,330 / 520,161 / 523,920 / 109,911 | 392,780 / 549,951 / 563,991 / 98,070 |
| `SLOAD` + `SSTORE` + `LOG0` loop, 30 pairs | 272,421 / 306,430 / 318,431 / 27,611 | 178,160 / 209,850 / 214,691 / 30,420 |
| Nested `CALL` loop, 30 pairs | 116,440 / 148,190 / 158,320 / 32,930 | 106,900 / 128,440 / 129,400 / 24,410 |

| WASM series (Node v26.5.0) | Runs | Median / p95 / p99 / IQR (ns) |
|---|---|---|
| First arithmetic call after instantiate | 25 | 66,700 / 241,410 / 3,668,263 / 30,260 |
| Repeated arithmetic call | 25 | 8,140 / 31,860 / 37,800 / 2,719 |
| Warm simple call | 2,000 | 3,950 / 6,180 / 14,950 / 2,360 |
| Warm 500-iteration loop | 200 | 83,020 / 98,300 / 127,600 / 11,620 |

Uphill scored Verification & Tests 95/100 in the same run.

## WebAssembly Footprint & Benchmarks

Earlier release measurements from `node bench/wasm-compare.mjs` (Node v26.5.0, `ReleaseSmall` + `wasm-opt -Oz`):

| Artifact / Workload | Metric |
| --- | --- |
| `guillotine_mini_core.wasm` (modular core, 51 C ABI exports, Frontier → Amsterdam) | **235,150 B raw** / **92.8 KiB gzip** |
| `guillotine_mini.wasm` (all-in-one reactor with linked BN254, BLS12-381, P256VERIFY) | **595,191 B raw** / **236.7 KiB gzip** |
| `precompile-100.wasm` (standalone Osaka EIP-7951 P256VERIFY) | **41,634 B raw** / **16.9 KiB gzip** |
| Cold instantiate (`core` / `full`) | **0.286 ms** / **0.318 ms** median |
| Warm contract call (`PUSH1 42 ... RETURN`) | **4.19 µs** median |
| Warm 500-iteration EVM loop | **73.57 µs** median |
| Osaka EIP-7939 `CLZ` (32 iterations) | **2.73 µs** median |

Every modular precompile (`01`..`11` + `100`) and both reactors are enforced by `zig build test-wasm-size` in CI (`wasm.yml`).

```bash
# Build just the 92.8 KiB gzipped core + SHA-256 precompile
zig build wasm-core wasm-precompile-02
```

## Architecture

```mermaid
flowchart TB
  C["51-Symbol C/WASM ABI (src/root_c.zig) · EVMC ABI 12 (src/evmc_exports.zig) · TS SDK (ts/)"] --> E["Evm(config) · src/evm.zig\nStorage · AccessList · Snapshots · Refunds · EIP-8037 2D Gas · Arena"]
  E --> F["Frame(config) · src/frame.zig\n1024-Slot Stack · Compiled Basic Blocks · Contiguous Memory · Lazy JUMPDEST"]
  E -. "optional vtable" .-> H["HostInterface · src/host.zig\nExternal Balances · Code · Nonces · Storage · Async RPC Injection"]
  F --> INS["15-Hook Inspector · src/inspector.zig\nEIP-3155 Traces · 6 Tracers · Time-Travel Debugger · SVG Flamegraphs"]
  F --> V["Pinned Voltaire · Primitives · Audited Rust Crypto (BN254, BLS12-381, KZG, P256) · Precompiles"]
  E --> V
```

## Tevm Ecosystem

Guillotine Mini is the minimal, spec-first Zig reference EVM in the **Tevm** Ethereum stack:

| Layer | Project | Role |
| --- | --- | --- |
| **Primitives & Crypto** | [Voltaire](https://voltaire.tevm.sh) (`evmts/voltaire`) | Ethereum primitives (`Address`, `Hash`, `U256`, RLP, ABI, SSZ) and native cryptography in Zig, TypeScript, and C ABI |
| **EVM Engines** | [Guillotine](https://guillotine.tevm.sh) (`evmts/guillotine`) | High-performance Zig `0.17.1` EVM (3-tier adaptive execution, native JIT, Block-STM, L2/multi-chain, C/EVMC/Node-API/Bun) |
| | **Guillotine Mini** ([mini.tevm.sh](https://mini.tevm.sh), `evmts/guillotine-mini`) | Minimal, spec-first Zig reference EVM (Frontier–Osaka + Glamsterdam + Bogotá EIP-8141, compact WASM ABI, Lean 4 oracle) |
| **Nodes & Plugins** | [ZEVM](https://zevm.sh) (`evmts/zevm`) | Embeddable Zig Ethereum execution and light-client node (`Voltaire` + `Guillotine`, `flat_lsm`, JSON-RPC, Engine API, shadow-diff, MCP) |
| | [`ape-zevm`](https://github.com/evmts/ape-zevm) (`evmts/ape-zevm`) | ApeWorX Python plugin for ZEVM |
| | [Tevm](https://tevm.sh) (`evmts/tevm`) | TypeScript Ethereum node and developer toolkit for Browser, Bun, Deno, and Node.js |
| | [`tevm-effect`](https://github.com/evmts/tevm-effect) (`evmts/tevm-effect`) | Effect-native Tevm interface over ZEVM and Voltaire |
| **Apps & Frameworks** | [Stax](https://stack.tevm.sh) (`evmts/stax`) | Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser |
| | [Tevm Games](https://games.tevm.sh) (`evmts/tevm-games`) | Local-first browser arcade with Zig/WASM games and verifiable state channels on Base |
| **Benchmarks** | [`benchmark-methodology`](https://github.com/evmts/benchmark-methodology) · [`evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) | Cross-client Ethereum execution benchmarks ([benchmarks.tevm.sh](https://benchmarks.tevm.sh)) |

## Engineering & CI Tooling (Smithers)

Maintainers test, cache, audit, and automate releases for this repository using **[Smithers](https://smithers.sh)** ([smithers.sh/evmts/guillotine-mini](https://smithers.sh/evmts/guillotine-mini)), publishing a live **Lighthouse Backpressure Audit Report** at **[mini.tevm.sh/audit/](https://mini.tevm.sh/audit/)**. Smithers is maintainer CI/factory tooling and is never required to embed or run Guillotine Mini.

```bash
uphill --compact                                    # 6-category continuous quality metrics
bun .smithers/scripts/generate-audit-report.ts      # Lighthouse HTML/JSON/MD audit report
bun .smithers/scripts/sync-wiki-feed.ts --check     # Obsidian wiki & Mythical History checks
bun test ./.smithers/scripts/                       # Trust, auth, home, audit & wiki tests
```

## Docs & Resources

- **Documentation & Live Playground**: [mini.tevm.sh](https://mini.tevm.sh) · [mini.tevm.sh/play](https://mini.tevm.sh/play) · [mini.tevm.sh/audit/](https://mini.tevm.sh/audit/) · [The Tevm Stack](docs/src/pages/stack.mdx)
- [CONTRIBUTING.md](CONTRIBUTING.md) — setup, test suites, and contribution workflow
- [NATIVE_RELEASE.md](NATIVE_RELEASE.md) — native Zig embedding notes
- [CLAUDE.md](CLAUDE.md) — deep EVM debugging guide (7-checkpoint spec-fix method, Lean 4 oracle)
- [Glamsterdam hardfork roadmap](docs/HARDFORK_ROADMAP.md) — audit baseline and staged implementation

## License

See [LICENSE](LICENSE).
