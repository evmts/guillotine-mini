# EVMC and fork conformance

Run the EVMC host and the official state tests separately. EVMC exercises the
shared-library boundary. The state-test runner applies complete transactions.
A successful run of either cannot establish support in a downstream package
that pins different engine revisions.

## Compare native EVMC libraries

Use Zig 0.17.1, Rust, a C compiler, and libunwind development files on Linux
x86-64. Build this checkout alongside [Guillotine at c524b139](https://github.com/evmts/guillotine/commit/c524b139e71df3236e8b692621d520c78216f746).
The Guillotine source archive omits `sdks/` and `specs/`, so use a source
checkout containing those directories.

```sh
# The Guillotine build uses Foundry's solc index.
export SVM_RELEASES_LIST_JSON="$(mktemp)"
curl -fLsS https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/list.json \
  -o "$SVM_RELEASES_LIST_JSON"
(cd ../guillotine && zig build evmc -Doptimize=ReleaseFast -Dstrip=true)
zig build evmc -Doptimize=ReleaseFast
cc -O2 -std=c11 -Wall -Wextra -Werror -I../guillotine/sdks/c/include \
  test/evmc/evmc_interop_test.c -ldl -o zig-out/evmc_interop_test
zig-out/evmc_interop_test ../guillotine/zig-out/lib/libguillotine_evmc.so \
  zig-out/lib/libguillotine_mini_evmc.so
```

The host checks ABI 12, library names, versions, status, gas, refund, output,
storage, balances and logs. It runs each case with fresh and reused VMs and
routes nested messages from Guillotine into Mini. It also injects corruptions
to check that the comparisons actually detect them. A zero exit means all
pinned outcomes held, including differences labeled `diverge`. Require
`diverge=0` as well for full interchangeability. Any unrecognized difference
or change to a known result fails the test. Investigate the affected field
before updating a pin in `evmc_interop_cases.h`.

### Host responsibilities

Supply the [EVMC ABI 12 callbacks](https://github.com/ethereum/evmc/blob/v12.1.0/include/evmc/evmc.h)
for each frame. The client snapshots and restores state, handles CALL
transfers, executes child messages and retains slot warmth and transient
storage across messages in one transaction. A SELFDESTRUCT callback records
a transfer even for an older contract that keeps its code under
[EIP-6780](https://eips.ethereum.org/EIPS/eip-6780).

When invoking `execute` for CREATE or CREATE2, pass the init code through
the code argument and the chosen address through `recipient`. The init
frame sees empty calldata. [Guillotine's creation tests](https://github.com/evmts/guillotine/blob/a1c462af2a27631cd9990f9207ccff3fecb9f711/test/evmc_test.zig#L615-L680)
include validation and code deposit in this operation. Both Guillotine
engines charge 16 gas for the fixture's instructions and 200 more for the
one-byte runtime code. Avoid charging for that byte a second time. The
same input through evmone 0.18.0 reports 16 gas and leaves the deposit
to its client. For a nested CREATE the VM instead invokes `host.call` with
the init code in the child message input.

### Earlier results on 2026-12-27

Guillotine was held at c524b139. The [Mini baseline](https://github.com/evmts/guillotine-mini/commit/c1cba48b5ebf2f6625288779920fcced43064902)
and this change both report ABI 12 and version 0.2.1.

| Mini revision | Agreement | Known differences | Unexpected results |
| --- | ---: | ---: | ---: |
| c1cba48b | 17 | 14 | 0 |
| [0672cdf1](https://github.com/evmts/guillotine-mini/commit/0672cdf1e297fd76556766a60f647bb17a952e39) | 24 | 7 | 0 |

Each run made 2,640 executions and caught all ten injected faults.
Seven checks cover the corrected behaviors. The host already transferred
CALL value. DELEGATECALL uses the recipient's storage while retaining the
sender as CALLER. BLOBHASH reads the host's versioned hashes. Out-of-bounds
RETURNDATACOPY returns invalid memory access. Before their respective forks,
PUSH0, MCOPY and CLZ return undefined instruction. Opcode 0xfe still returns
invalid instruction.

At 0672cdf1 the discrepancies involved CREATE init code, a nested
value transfer, warm slots and transient storage shared across messages,
historical BLOCKHASH and SELFDESTRUCT balances. The experimental revision
remains a separate policy difference. Guillotine rejects it and Mini
selects its newest fork. Use an explicit, verified fork.

### Results on 2026-12-28

At [e12f6d63](https://github.com/evmts/guillotine-mini/commit/e12f6d635a4c27cc6e5adad2079c9825e3a0d4e5)
Mini agrees with [Guillotine 4a93feef](https://github.com/evmts/guillotine/commit/4a93feef)
on 41 of 42 cases, in 3,600 executions. Only the experimental revision
still differs. The fixes are in [52d5f2e](https://github.com/evmts/guillotine-mini/commit/52d5f2e).

Agreement between two related engines does not show that either is right, so
the same cases also ran on [evmone 0.18.0](https://github.com/ethereum/evmone/releases/tag/v0.18.0).

| Disagreement at 0672cdf1 | evmone 0.18.0 | Outcome |
| --- | --- | --- |
| `create-message` | Runs the init code in `code`, and leaves the 200 gas deposit to the client | Mini fixed |
| `nested-value-call` | Same as Guillotine | Mini fixed |
| `warm-slot-from-host` | Same as Guillotine | Mini fixed |
| `transient-from-host` | Same as Guillotine | Mini fixed |
| `blockhash` | Same as Guillotine | Mini fixed |
| `selfdestruct` | Same as Guillotine | Mini fixed |
| `experimental-revision` | Runs its newest fork, like Mini | Policy difference, kept |

evmone matches the expected outcome in 38 of 42 cases. The other four are
the experimental revision and three CREATE cases that charge the code deposit.
To repeat the run, set `va` in `main` to `evmc_create_evmone`, `evmone` and
`0.18.0`. evmone needs `GLIBCXX_3.4.32`, which Debian 12 does not have.

## Reproduce the fork checks

The [Ethereum execution-specs tests v21.0.3](https://github.com/ethereum/execution-specs/releases/tag/tests%40v21.0.3)
archive is about 945 MB. The repository downloader verifies its SHA-256. Set `EEST_FIXTURES_DIR` to the extracted
`state_tests` directory. These commands run from the Mini repository root.

```sh
work=$(bash scripts/fetch-eest-fixtures.sh)
export EEST_FIXTURES_DIR="$work/fixtures/state_tests"
zig build eest-runner -Doptimize=ReleaseFast -- \
  --dir="$EEST_FIXTURES_DIR" --fork=Osaka,Amsterdam --jobs=2 --show-failures=5 --json
```

Any failure makes the command exit nonzero. For Guillotine, run the
following with the same fixtures.

```sh
(cd ../guillotine && zig build state-tests -Doptimize=ReleaseFast \
  -Dspec-report="$work/guillotine.json" -Dspec-fork=Osaka)
```

| Path | Fork | Passed | Failed | Skipped |
| --- | --- | ---: | ---: | ---: |
| Guillotine native c524b139 | Osaka | 14,664 | 0 | 0 |
| Mini native 0672cdf1 | Osaka | 14,664 | 0 | 0 |
| Mini native 0672cdf1 | Amsterdam | 4,374 | 12,533 | 0 |
| Mini native e12f6d63 | Osaka | 14,664 | 0 | 0 |
| Mini native e12f6d63 | Amsterdam | 16,907 | 0 | 0 |

Mini reported no parse errors. Most Amsterdam failures at 0672cdf1 came
from the runner, which applied Osaka transaction gas. The engine also missed
the state gas for a root value transfer to a new account
([9632da6](https://github.com/evmts/guillotine-mini/commit/9632da61888a0bd065cb1da0e719aa7aecb33d48)).

Guillotine's native runner excludes Amsterdam. The Osaka-only filter did not
select any Amsterdam cases. Count Amsterdam as unsupported in Guillotine, even
when the report shows zero skips for the Osaka run.

## Verify the WASM execution path

With the same `EEST_FIXTURES_DIR` and a Node 22+ runtime, run
`zig build wasm test-wasm`. This run used Binaryen 134. The full reactor
passed 34 of 34 tests and the modular reactor passed 36 of 36. Both
passed all 20 Osaka EIP-7939 CLZ gas-boundary fixtures. For these
zero-value, empty-calldata calls the test installs contract code and storage,
runs the bytecode and compares success, receipt gas, empty logs and the
written storage slot with the official expected results. It adds the
21,000 intrinsic gas and applies the refund capped at one fifth of gross
gas before comparing cumulative gas for each single-transaction case.

This is a focused check of the WASI reactor. It does not verify the full
post-state root, transaction validation or an Amsterdam WASM execution path.

## Downstream native check

[ZEVM be0b20b0](https://github.com/evmts/zevm/commit/be0b20b05bb04343d939b14b7d06cf40eab8af29)
uses [its own engine revisions](https://github.com/evmts/zevm/blob/be0b20b05bb04343d939b14b7d06cf40eab8af29/native-dependencies.json).
With Zig 0.15.2 and the [ethereum/tests archive pinned by ZEVM](https://github.com/evmts/zevm/blob/be0b20b05bb04343d939b14b7d06cf40eab8af29/tools/latest_fork_state_baseline.json),
`zig build verify-latest-state -Doptimize=ReleaseFast` completed all 37,724
selected Cancun and Prague cases with no failures or quarantines. That
runner covers neither Osaka nor Amsterdam, and does not exercise the Mini
EVMC changes here.
