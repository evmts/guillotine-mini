# `src/lean_sphincs.zig` — Keccak-256 `LeanSphincs` V2 Stateless Hash-Based Signatures

## Overview

`src/lean_sphincs.zig` implements **LeanSphincs V2**, a pure-Zig, Keccak-256 stateless hash-based post-quantum signature scheme (FIPS-205 / SLH-DSA architecture) used by the opt-in `0x0204` precompile (`src/pq_precompiles.zig`) and EIP-8141 smart-account verification flows. Keys, addresses, and signatures are byte-identical with `@tevm/voltaire` (Zig & TypeScript).

## Parameters & Presets

- **Base parameters**: `N = 16` (128-bit security), Winternitz `W = 16` (`WOTS_LEN1 = 32`, `WOTS_LEN2 = 3`, `WOTS_LEN = 35`).
- **Key & seed sizes**: `SEED_LENGTH = 48` (`sk_seed || sk_prf || pk_seed`), `PUBLIC_KEY_LENGTH = 32` (`pk_seed || pk_root`), `SECRET_KEY_LENGTH = 64`.
- **Presets**:
  - `fast_128` (`0`): `D = 22`, `H = 66` (`hp = 3`), FORS `K = 33`, `A = 6` -> **17,088-byte** signatures.
  - `small_128` (`1`): `D = 16`, `H = 64` (`hp = 4`), FORS `K = 22`, `A = 8` -> **13,168-byte** signatures.

## Construction & Security Properties

1. **Domain separation**: `deriveDomainSeed` binds every hash call to `"LEANSPHINCS-V2-SEED" || preset || pk_seed`, ensuring signatures cannot verify across presets (`fast_128` vs `small_128`).
2. **ADRS tweakable hashing**: Every WOTS+ chain step, XMSS tree node, FORS leaf, and PRF call hashes explicit domain tags (`0x00..0x06`) and big-endian `(layer, tree, kp, chain, hash_idx)` coordinates via Keccak-256.
3. **Zero heap allocation on verify**: `verify()` operates strictly on fixed stack buffers (`MAX_SUBTREE_LEAVES = 256`) and compares the reconstructed top root with `pk_root` using `std.crypto.timing_safe.eql`.
4. **Cross-language vector parity**: Inline tests assert exact public key, signature prefix, derived Ethereum address (`keccak256(pk)[12..32]`), tamper rejection, and cross-preset rejection against `@tevm/voltaire`.

## Public API

- `keyGenFromSeed(seed, preset) KeyPair`
- `sign(allocator, message, secret_key, preset, opt_rand) Error![]u8`
- `verify(signature, message, public_key, preset) bool`
- `deriveAddress(public_key) [20]u8`

## Related Modules

- `src/pq_precompiles.zig` — Precompile `0x0204` wrapper exposing `LeanSphincs.verify`
- `docs/src/pages/guides/post-quantum.mdx` — Post-quantum execution guide
