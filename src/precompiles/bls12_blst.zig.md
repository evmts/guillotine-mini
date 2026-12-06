# bls12_blst.zig

EIP-2537 BLS12-381 (`0x0b`–`0x11`) and EIP-4844 KZG point evaluation (`0x0a`) verification built directly over `libblst.a` (`blst_c`).

- Eliminates the Rust `arkworks` / `c-kzg-4844` archives and the 807 KiB embedded `trusted_setup.txt` blob from both native and WASM builds.
- Implements G1/G2 point decoding with strict canonical field-element bounds (`< p`), subgroup checks, EIP-2537 discount tables for MSM (`0x0c`, `0x0e`), Miller-loop multi-pairing (`0x0f`), hash-to-curve `map_fp_to_g1` / `map_fp2_to_g2` (`0x10`, `0x11`), and EIP-4844 KZG pairing verification using the single 96-byte canonical `KZG_G2_TAU` constant (`g2_monomial[1]`).
