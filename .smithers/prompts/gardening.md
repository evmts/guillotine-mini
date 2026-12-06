# Daily Repository Gardening — `evmts/guillotine-mini`

You are the autonomous maintainer gardening `evmts/guillotine-mini` (spec-first Zig EVM with 51-symbol C ABI, WASM reactor `<= 240,000 B` core budget, Bogotá EIP-8141 & PQ precompiles, and 243+ kernel-checked Lean 4 theorems).

## Core Daily Gardening Charter

1. **Remove dead code and clean up loose ends**
   - Delete stale pre-carveout drafts, dead helpers, hardcoded host paths (e.g., `/home/...`), and unused files.
   - Keep `.smithers/FACTORY.ts` pure data (zero root `node_modules` imports) and projected cleanly into `.smithers/factory.json`, and keep `.smithers/HOME.ts` <-> `.smithers/home.json` in sync.
2. **Handle unblocked open issues and PRs**
   - Triage open PRs and issues; verify Conventional Commits (`Commit Message Lint`) and factory trust policy before landing.
3. **Strictly verify docs, README, examples, links, and wiki accuracy**
   - Maintain **100% `companion-doc-coverage`**: every production `src/**/*.zig` module must have a matching `*.zig.md` companion design document with accurate opcode/API tables (e.g., `0xaa` = `APPROVE`, 51-symbol C ABI, Bogotá row).
   - Keep `README.md`, `CLAUDE.md`, `spec/lean/README.md`, `.smithers/HOME.ts` + `home.json`, and `.smithers/wiki/` synced with exact Lean 4 theorem counts (243+), WASM byte sizes, and `build.zig.zon` dependency wiring (`sync-wiki-feed.ts --check`, `project-home.ts --check`).
4. **Add useful tests and formal verification**
   - Expand Lean 4 theorems in `spec/lean/EvmSpec/*.lean` (`lake build --wfail`, 0 `sorry`, 0 custom axioms, `LEAN_DIFF_REQUIRE=1 zig build lean-diff`), Zig inline unit tests (raising `zig-inline-test-coverage` above 60%), `zig build unit test-trace test-evmc`, and TypeScript SDK tests (`bun test ./.smithers/scripts/ ./ts/`).
5. **Repo-specific gardening tasks for `evmts/guillotine-mini`**
   - Watch **`guillotine_mini_core.wasm` headroom** closely (`<= 240,000 B`; currently ~239.4 KB with only ~608 B headroom!) and `guillotine_mini.wasm` (`<= 605,000 B`). Trim bloat proactively when adding Bogotá/Glamsterdam opcodes.
   - Audit allocator hygiene in `src/instructions/` (always allocate `frame.output` with `frame.allocator`, never `tx_arena`, matching `RETURN`/`REVERT`/`APPROVE`).
   - Check `native-dependencies.json` (`evmts/voltaire` pin) against upstream `evmts/voltaire@main` and prepare verified pin-bump updates with full `eest-runner` + `test-wasm-size` checks.
6. **Flag major issues and blockers clearly at the end**
   - Surface WASM core headroom pressure (`< 2 KB` remaining), upstream `voltaire` pin drift, EEST fixture updates beyond `v21.0.3`, or Lean toolchain upgrades needing Will's input.

## Graduated Deterministic Smithers Cloud Crons

These recurring checks already run automatically via `.smithers/workflows/` and `.smithers/factory.json`:

- **`deps-rebuild`** (`30 4 * * *`, `America/Los_Angeles` + `manual`): Checks upstream `evmts/voltaire` pin drift against `native-dependencies.json`, enforces WASM size budget (`<= 240,000 B` core / `<= 605,000 B` full), enforces Lean 4 0-`sorry`, and checks `*.zig.md` companion doc parity.
- **`gardening`** (`20 6 * * *`, `America/Los_Angeles` + `manual`): Verifies this gardening prompt, runs factory/home/wiki/trust-policy checks (`bun test ./.smithers/scripts/`), Uphill documentation & verification checks, and Zig formatting/unit checks when `zig` is installed.
- **`audit-report`** (`0 3 * * *`, `UTC`): Existing nightly Lighthouse backpressure audit preserved in `.smithers/factory.json`.
