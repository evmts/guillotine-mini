# Changelog

All notable changes to `evmts/guillotine-mini` are documented in this file.

## Unreleased

## 0.3.0 - 2026-12-28

### Added
- **Agent skill (`skills/guillotine-mini/SKILL.md`)**: how to run bytecode with the TypeScript SDK, with seven runnable examples in `examples/skill/`. `node --test test/skill.test.mjs` runs each example against the built WASM and compares its output. The skill is in the npm package and at `mini.tevm.sh/SKILL.md`.

### Changed
- **Breaking: Zig 0.17.1 is the minimum version** for Zig consumers. 0.2.1 needed 0.15.1.
- **TypeScript declarations** are compiled. `types` points at `dist/*.d.ts` instead of the `ts/*.ts` sources.

### Fixed
- **BN254 multiplication (`0x07`)**: some specially constructed scalars crashed Debug and ReleaseSafe builds. The published WebAssembly files are not safe builds and returned correct results in tests.
- **Frame reservation in safe builds**: the 1,025-frame list no longer gets filled with a debug pattern for each new `Evm`. Results are unchanged.
- **Edge worker on Amsterdam**: `eth_estimateGas` and `eth_createAccessList` use the Amsterdam base charge, calldata floor and access list prices. They previously returned Osaka intrinsic gas.
- **Call depth in Debug builds**: nested calls and creations reach the 1,024 depth limit on an 8 MiB stack. They previously overflowed a 16 MiB stack in Debug. Each level now keeps only the values it needs while the child runs.
- **Debug spec runs**: `zig build specs` recovers EIP-7702 authorities with optimized code in Debug. The two `many_delegations` fixtures no longer reach the 60-second limit for each case.
- **Empty accounts before Spurious Dragon**: when a nested call fails, an account that it created with a zero balance is now deleted from the host. It previously stayed as an existing empty account.
- **EVMC host state**: storage, account access, transient storage, block hashes, child calls and selfdestructs go through the host's ABI 12 callbacks. `CREATE` and `CREATE2` children run the init code that the host supplies. The VM reports version 0.3.0.
- **EVMC logs, storage gas and refunds**: each log reaches the host when it is emitted, so logs keep their order around child calls. `SSTORE` gas and refunds follow the write status that the host returns, so they stay correct when several messages of a transaction write the same slot. `gas_refund` can be negative. The host must discard the storage writes and logs of a message that fails. Mini no longer undoes or withholds them itself.
- **Amsterdam gas**: a value transfer to an empty account charges state gas for the new account, so `gasUsed` changes on this fork. Transaction gas is split into regular and state gas, state charges settle on both fixture paths, and failed delegation preparation rolls back.
- **Workers**: a failed JSON-RPC call or Genesis error is reported to the caller instead of being lost.
- Forked storage now retains committed writes and clears across calls. Reverted writes leave seeded values intact.
- Wait for asynchronous execution before using synchronous methods on the same handle. The SDK rejects overlapping synchronous access.
- **Fork-mode traces**: `trace`, `callTrace` and `flamegraphSvg` recorded every abandoned attempt of a call that restarted for missing state. They now record the final attempt only.
- **`GuillotineEvm` state handling**: overlapping calls on one instance run in order instead of returning each other's results. A failed state read no longer leaves the instance unusable. `CallOptions` such as `accessList` and `origin` no longer apply to later calls, and `dispose()` waits for a call in flight.
- **`decodeRevert()`** returns `null` after a successful call and reports `panicCode` and `halt` in the `DecodedRevert` type. **`hexToBytes()`** rejects strings such as `0x1g` instead of decoding part of them.
- **Edge worker**: `eth_estimateGas` returns a limit that succeeds through nested calls and covers EIP-7623 and access list costs. Malformed requests, contract creation and unknown tracers get JSON-RPC errors.
- **Simulation at exactly the intrinsic gas** runs in the EVM: transfers appear in call traces, precompiles are charged and empty contract creations succeed.
- **README TypeScript example**: updated Quick Start to show the tested `examples/skill/run-bytecode.ts` (`callSync`) example run in CI.

## 0.2.1 - 2026-12-10

### Added
- **Pinned SMT suite (`verify/smt/`)**: 22 Z3 proofs over 23 SHA-256-pinned Zig source spans, with `--self-test` requiring 29 mutations to fail.
- **`EvmSpec/Refinement.lean`**: 29 theorems (273 total) for the arithmetic the Zig code relies on, with hypothesis witnesses and pinned axiom audits.
- **`MEMORY.md` and `zig build check-memory-audit`**: ownership registry for 356 production scopes with a drift check.
- **Havoc fuzzing (`src/havoc_fuzz_test.zig`)**: allocation-failure sweep and one-shot injection over generated programs, plus threaded parity against a sequential oracle.
- **Benchmark parity gates**: native and WASM benchmarks check every result and report median, p95, p99 and IQR for interleaved cold and warm rounds.

### Fixed
- Ship compiled ES modules for Node.js consumers of the npm package.
- **Allocation failure inside nested `CALL`/`CREATE`**: a refused allocation in a child frame was reported as a failed child, so the parent continued and the transaction could succeed with a different result. `src/oom_latch.zig` records the failure and every commit point now rolls back with `OutOfMemory`.
- **`POP` exception order**: stack underflow is checked before the base gas charge, as in EELS.
- **Partial-transfer leaks on allocation failure** in `compiled_code.zig` and `call_result.zig`.

## 0.2.0 - 2026-11-27

### Added
- **Universal `@tevm/guillotine-mini` TypeScript/WASM SDK (`ts/`)**: Zero-dependency runtime supporting browsers, Cloudflare Workers, Deno, Bun, and Node 22+ via a ~1 KB pure-JS WASI Preview 1 shim (`ts/wasi-shim.ts`), `GuillotineEvm` with `Symbol.dispose`, modular precompile loader (`ts/precompiles.ts`), async JSON-RPC state forking (`ts/fork.ts`), and `cloudflare/evm-worker.ts` edge RPC Worker.
- **Official EEST `tests@v21.0.3` Parallel Runner & CI Gate**: Added `scripts/fetch-eest-fixtures.sh` (SHA-256 verified) and `zig build eest-runner` (`test/specs/eest_cli.zig`), achieving **66,652 / 66,652 (100.00%, 0 failed, 0 skipped)** across Frontier through Osaka in ~18.5 s and gating every push in CI.
- **Full Glamsterdam (Amsterdam) EIPs**: Implemented EIP-7708 (ETH transfer system logs), EIP-7843 (`SLOTNUM`), EIP-7928 (revert-aware `BalRecorder`), EIP-7954 (64 KiB code / 128 KiB initcode), EIP-8024 (`DUPN`/`SWAPN`/`EXCHANGE`), EIP-8037 (3-register LIFO 2D state gas reservoir), EIP-8038 (state-access repricing), and EIP-8246 (no-burn self-destruct).
- **Lean 4 Formal Verification Expansion (`spec/lean/`)**: Expanded from 60 to **210 machine-checked theorems** (0 `sorry`, 0 custom axioms) with new `EvmSpec/MultiFrame.lean` (multi-frame checkpoint/rollback isolation) and `EvmSpec/AmsterdamGas.lean` (EIP-8037 2D gas conservation).
- **C99 Single-Header API & EVMC ABI 12 Shared Library**: Added `include/guillotine_mini.h` covering all 51 `evm_*` symbols plus `evmc_create_guillotine_mini()`, and `zig build evmc` (`src/evmc_exports.zig`) producing `libguillotine_mini_evmc.{so,dylib}`.
- **51-Symbol C/WASM ABI**: Exported 7 new flamegraph and ABI revert decoder symbols (`evm_enable_flamegraph`, `evm_get_flamegraph_svg{_len}`, `evm_get_flamegraph_folded{_len}`, `evm_decode_revert_json{_len}`) in `src/root_c.zig`.
- **Live Browser WASM Debugger & Playground**: Added `docs/src/pages/play.mdx` and `WasmPlayground.tsx` (time-travel EIP-3155 scrubber, Stack/Memory/Storage/CallTree/SVG Flamegraph/RevertDecoder, and RPC transaction replay) backed by the real `guillotine_mini.wasm` staged in `docs.yml`.
- **Compiled Basic-Block Interpreter & Reusable EVM**: Landed `src/u256_math.zig`, `src/compiled_code.zig`, `ReusableEvm`, and lazy JUMPDEST bitmap construction (comptime-gated off on `wasm32` to keep `guillotine_mini_core.wasm` at 235,150 B / 92.8 KiB gzipped).
- **Reproducible WASM Benchmark**: Added `bench/wasm-compare.mjs` measuring bundle sizes and cold/warm latencies.

### Changed
- **Standalone `zig fetch --save` Support**: Replaced the sibling `../voltaire` path dependency in `build.zig.zon` with a URL+hash pinned Voltaire archive (`93c4e67ddaff`) so Zig consumers can fetch `guillotine-mini` standalone without external checkouts.
- **Minimalist Scope Restoration**: Carved out the duplicated `client/` and `client-ts/` client prototypes (preserved in history at commit `577c5fab`) while retaining `test/specs/header_validator.zig` and `src/bench_utils.zig`; active full-client development lives in `evmts/zevm` and `evmts/guillotine`.
- **100% Companion Module Docs & Zero-Panic Safety**: Added missing companion `*.zig.md` design docs (100% coverage) and eliminated all production `@panic`, `unreachable`, and empty `catch {}` blocks.

### Fixed
- **1024-Slot Stack Overflow Guard**: Caught via the Lean 4 differential fuzzer and fixed `Frame.effectiveStackCap()` (`ensureTotalCapacityPrecise`) so `PUSH` beyond 1024 items always faults at depth 1024.
- **Regex Spec Filter Engine**: Replaced broken substring matching in `test/utils.zig` with a zero-allocation Thompson NFA supporting `.*`, `(a|b)`, and `[^...]`.
- **Lazy Native KZG Trusted Setup**: Lazily initialize Voltaire's embedded KZG trusted setup on native EIP-4844 `0x0a` calls (gated off on `wasm32` to avoid inflating WASM bundles).
- **EIP-6780 / EIP-8246 Cross-Fork Guard**: Gated balance-preserving self-destruct cleanup strictly on `supportsAmsterdam(hardfork)` so Cancun/Prague/Osaka match all 66,652 EEST cases.

## 0.1.0 - 2026-11-25

- First tagged public release with Frontier through Osaka support (`CLZ` EIP-7939, `P256VERIFY` EIP-7951), WASI Preview 1 WASM reactor with linked Rust cryptography, modular precompile bundles, 15-hook `Inspector`, 6 tracers, `StateOverlayHost` simulation, time-travel `DebugSession`, gas flamegraphs, 10 runnable Zig examples, and the initial Lean 4 differential oracle (`14,784` vectors).
