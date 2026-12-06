# `src/precompiles/blst_c.zig`

Minimal `@cImport` wrapper for `blst.h` so `bls12_blst.zig` can link directly against `libblst.a` without pulling `libc-kzg-4844.a`, the 807 KiB ASCII trusted setup file, or Rust `libcrypto_wrappers.a`.
