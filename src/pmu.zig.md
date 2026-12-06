# `src/pmu.zig`

Cross-platform hardware performance counter (`perf_event_open(2)` on Linux, `getrusage` + `CNTVCT_EL0`/`RDTSC` ticks on macOS/fallback) collector for `guillotine-mini` microarchitecture benchmarks.

## Responsibilities
- Opens optional Linux hardware PMU counters (`cycles`, `instructions`, `branches`, `branch_misses`, `cache_references`, `cache_misses`, `l1d_loads`, `l1d_load_misses`) without requiring root when `perf_event_paranoid <= 2`.
- Gracefully degrades to `getrusage` + monotonic hardware cycle/tick counter when hardware PMU is restricted or on macOS (where `scripts/arch-profile.mjs xctrace` provides non-root Apple Silicon CPU Counters).
- Zero heap allocations and zero panics; verified via `zig build test-microarch`.
