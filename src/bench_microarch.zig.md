# `src/bench_microarch.zig`

Architecture-aware CPU cache-pressure, branch-prediction, and hot-struct cache-line regression suite for `guillotine-mini`.

## Coverage
- **Compile-time hot-struct cache-line gates**: locks byte budgets for `evm.StorageKey`, `bytecode.Bytecode`, `evm.BlockContext`, `call_result.CallResult`, `trace.TraceEntry`, and `frame.Frame`.
- **L1d -> L2 -> L3 working-set ladders**: dependent pointer-chase calibration, `Storage.get` working-set ladder (`64 -> 4K -> 32K` slots), and `Bytecode.isValidJumpDest` (`128B` inline vs `24KB`/`256KB` heap bitset).
- **Predictable vs chaotic 50/50 branch-prediction pairs**: `Bytecode.isValidJumpDest`, real EVM `JUMPI`, and monomorphic vs polymorphic EVM opcode dispatch (BTB pressure).
- Emits `guillotine-mini-microarch.v1` JSON for statistical Mann-Whitney U + 95% bootstrap CI comparison via `scripts/arch-profile.mjs compare`.
