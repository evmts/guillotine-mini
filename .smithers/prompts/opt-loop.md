# Guillotine Mini Performance & Microarchitecture Optimization Loop

Use this loop whenever optimizing EVM execution, bytecode jumpdest checks, storage/access-list lookups, or WASM/native code size.

## 1. Environment & Baseline
```sh
bash scripts/agent-env.sh --doctor
node scripts/observability-lint.mjs --stats
bash scripts/agent-env.sh -- zig build bench-microarch-build -Doptimize=ReleaseFast
./zig-out/bin/bench_microarch --iterations=15 --warmup=3 --check-invariants --json /tmp/gm-before.json
node scripts/arch-profile.mjs static --binary ./zig-out/bin/bench_microarch --cpu apple-m3 --write-baseline /tmp/gm-static-before.json
```

## 2. Diagnose Before Editing
- Inspect `struct_layouts` for cache-line spill (`64B` x86 / `128B` Apple Silicon).
- Inspect `derived_pairs` for L1->L3 cache knees (`cache/storage_*`, `cache/jumpdest_*`) and branch-mispredict penalties (`branch/evm_jumpi_*`, `branch/evm_dispatch_*`).
- Inspect `static` output for high-spill hot functions, indirect branches, and low `LLVM-MCA IPC`.
- On macOS, capture non-root hardware PMU counters via `node scripts/arch-profile.mjs xctrace -- ./zig-out/bin/bench_microarch --filter branch/evm_dispatch --iterations=5`.

## 3. Prove & Gate
```sh
./zig-out/bin/bench_microarch --iterations=15 --warmup=3 --check-invariants --json /tmp/gm-after.json
node scripts/arch-profile.mjs compare /tmp/gm-before.json /tmp/gm-after.json --max-regression-pct 5
bash scripts/agent-env.sh -- zig build test-microarch && zig build unit
node evals/runner.mjs --self-check
```
Keep a change ONLY if Mann-Whitney U (`p < 0.05`) and 95% bootstrap CI confirm a genuine win without regressing spec parity, WASM size (`<= 240,000 B`), or `*.zig.md` companion doc parity.
