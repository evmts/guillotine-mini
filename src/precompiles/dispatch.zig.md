# dispatch.zig

Compact precompile dispatcher (`0x01`–`0x11`, `0x100`) bridging Voltaire's pure-Zig crypto primitives and `bls12_blst.zig`:

- `0x01` (`ECRECOVER`): pure-Zig `crypto.secp256k1.recoverPubkeyAllowHighS` + `std.crypto.hash.sha3.Keccak256` (zero Rust `keccak_asm` dependency).
- `0x0a` (`POINT_EVALUATION`, EIP-4844): `Sha256` versioned-hash check + `bls12_blst.verifyKzgProof` (exposes `kzg_builtin_setup = true` so `Evm` skips loading `trusted_setup.txt`).
- `0x0b`–`0x11` (EIP-2537 BLS12-381): delegated directly to `bls12_blst.zig` over `libblst.a`.
- `0x07` (`BN254MUL`): `bn254_mul.zig` rewrites the scalars that crash the pinned Voltaire in safe builds, then delegates to `builtins`.
- `0x02`–`0x06`, `0x08`, `0x09`, `0x100`: delegated to Voltaire's pure-Zig `builtins` precompiles.
