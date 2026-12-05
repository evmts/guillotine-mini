# `src/pq_precompiles.zig` — Opt-In Post-Quantum Precompile Overrides

## Overview

`src/pq_precompiles.zig` provides pure-Zig, native- and `wasm32`-compatible `PrecompileOverride` implementations for experimental post-quantum cryptography. Mainnet hardforks keep experimental lattice/PQ precompiles disabled by default; embedders enable them explicitly via `EvmConfig.precompile_overrides = &pq_precompiles.all_overrides`.

## Precompile Addresses & Gas Schedules

| Address | Constant | Purpose | Gas Formula |
| --- | --- | --- | --- |
| `0x0200`–`0x0202` | `MLDSA44/65/87_ADDRESS` | Reserved for FIPS-204 ML-DSA (provided by Zig 0.17+ Guillotine/Voltaire) | Custom override |
| `0x0203` | `NTT_ADDRESS` | 2-op negacyclic NTT over $\mathbb{Z}_q[X]/(X^n + 1)$ | `600 + n` (`1,112` Falcon / `856` ML-DSA) |
| `0x0204` | `LEAN_SPHINCS_ADDRESS` | Keccak-256 `LeanSphincs` V2 128-bit signature verification | `150,000 + 6 * ceil(len / 32)` |

## Wire Formats

### `0x0203` Negacyclic NTT (`executeNtt`)

- Input layout: `ring_id (1 B) || op (1 B) || coeffs (n * elem_bytes, big-endian)`
  - `ring_id = 0`: Falcon ($q = 12289$, $n = 512$, `u16` elements, 1,026 B total)
  - `ring_id = 1`: ML-DSA ($q = 8380417$, $n = 256$, `u32` elements, 1,026 B total)
  - `op = 0`: forward negacyclic NTT; `op = 1`: inverse negacyclic NTT
- Validation: rejects short/mismatched lengths, unknown `ring_id`/`op`, and any coefficient `>= q` with `error.InvalidInput` before computation; charges gas before executing.

### `0x0204` `LeanSphincs` V2 (`executeLeanSphincs`)

- Input layout: `preset (1 B: 0=fast_128, 1=small_128) || public_key (32 B) || signature (sig_bytes) || message`
- Output: 32-byte big-endian boolean word (`0x00..01` on valid signature, `0x00..00` on invalid/short/unknown-preset input). Charges saturating gas before verification (`error.OutOfGas` if insufficient).

## Related Modules

- `src/lean_sphincs.zig` — Core Keccak-256 `LeanSphincs` V2 implementation
- `src/evm_config.zig` — `PrecompileOverride` and `PrecompileOutput` definitions
- `docs/src/pages/guides/post-quantum.mdx` — Post-quantum execution guide
