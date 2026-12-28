//! EIP-7702 authority recovery behind a C ABI.
//!
//! build.zig compiles this file as its own library so Debug spec runs can
//! recover signatures with optimized curve code. One Debug transaction may
//! carry more than a thousand authorization tuples, and unoptimized
//! secp256k1 recovery alone exceeds the 60-second limit for each case. Only this
//! library is optimized: the EVM and the runner keep the requested mode.
const primitives = @import("voltaire");

/// Writes the recovered authority to `authority` and returns true, or returns
/// false when the signature has no valid signer.
export fn guillotine_spec_recover_authority(
    chain_id: u64,
    address: *const [20]u8,
    nonce: u64,
    y_parity: u8,
    r: *const [32]u8,
    s: *const [32]u8,
    authority: *[20]u8,
) callconv(.c) bool {
    const auth: primitives.Authorization.Authorization = .{
        .chain_id = chain_id,
        .address = .{ .bytes = address.* },
        .nonce = nonce,
        .v = y_parity,
        .r = r.*,
        .s = s.*,
    };
    const recovered = auth.authority() catch return false;
    authority.* = recovered.bytes;
    return true;
}
