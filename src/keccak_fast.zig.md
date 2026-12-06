# keccak_fast.zig

Compact pure-Zig Keccak-256 (`Keccak-f[1600]`) implementation with single-block 32-byte and 64-byte fast paths.

Replaces unspecialized `std.crypto.hash.sha3.Keccak256` on the hot `KECCAK256` opcode path so both `ReleaseFast` (2-round unrolled) and `ReleaseSmall` (single-round loop) run faster and take less code than `std.crypto.keccak_p`.
