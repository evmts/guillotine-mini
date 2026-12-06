//! Minimal C binding wrapper for `blst.h` used by EIP-2537 BLS12-381 and
//! EIP-4844 KZG point evaluation without linking `libc-kzg-4844.a` or Rust crates.
pub const blst = @cImport({
    @cInclude("blst.h");
});

test "blst_c: generator points are non-null" {
    const std = @import("std");
    try std.testing.expect(blst.blst_p1_generator() != null);
    try std.testing.expect(blst.blst_p2_generator() != null);
}
