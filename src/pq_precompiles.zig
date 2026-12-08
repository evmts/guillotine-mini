//! Opt-in Post-Quantum Precompile overrides for Guillotine Mini.
//!
//! Mainnet hardforks keep experimental lattice precompiles disabled by default.
//! Embedders testing post-quantum L2 or EIP-8141 wallet flows can attach these
//! `PrecompileOverride` entries to `EvmConfig.precompile_overrides`:
//! - `0x0203`: Experimental 2-op Negacyclic NTT over $\mathbb{Z}_q[X]/(X^n + 1)$
//!   (Falcon $q = 12289, n = 512$ and ML-DSA $q = 8380417, n = 256$)
//! - `0x0204`: Keccak-256 `LeanSphincs` V2 (128-bit FIPS-205-class stateless hash-based
//!   signatures, byte-compatible with Voltaire TS/Zig and Guillotine).
//!
//! Note: Addresses `0x0200`–`0x0202` are reserved for FIPS-204 ML-DSA-44/65/87 (shipped
//! natively in Zig 0.17.1 Guillotine & Voltaire).

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address.Address;
const evm_config = @import("evm_config.zig");
const PrecompileOverride = evm_config.PrecompileOverride;
const PrecompileOutput = evm_config.PrecompileOutput;
const lean_sphincs = @import("lean_sphincs.zig");

pub const MLDSA44_ADDRESS: Address = Address.fromU256(0x0200);
pub const MLDSA65_ADDRESS: Address = Address.fromU256(0x0201);
pub const MLDSA87_ADDRESS: Address = Address.fromU256(0x0202);
pub const NTT_ADDRESS: Address = Address.fromU256(0x0203);
pub const LEAN_SPHINCS_ADDRESS: Address = Address.fromU256(0x0204);

pub const NTT_BASE_GAS: u64 = 600;
pub const NTT_PER_COEFF_GAS: u64 = 1;
pub const LEAN_SPHINCS_BASE_GAS: u64 = 150_000;
pub const LEAN_SPHINCS_PER_WORD_GAS: u64 = 6;

const Ring = struct {
    q: u64,
    n: usize,
    log2_n: u6,
    psi: u64,
    elem_bytes: usize,
};

const FALCON = Ring{ .q = 12289, .n = 512, .log2_n = 9, .psi = 49, .elem_bytes = 2 };
const MLDSA = Ring{ .q = 8380417, .n = 256, .log2_n = 8, .psi = 1753, .elem_bytes = 4 };

fn modPow(base_in: u64, exp_in: u64, modulus: u64) u64 {
    var result: u128 = 1;
    var base: u128 = base_in % modulus;
    var exp = exp_in;
    while (exp > 0) : (exp >>= 1) {
        if ((exp & 1) == 1) result = (result * base) % modulus;
        base = (base * base) % modulus;
    }
    return @intCast(result);
}

fn bitReverse(val: usize, log2_n: u6) usize {
    var x = val;
    var r: usize = 0;
    var i: u6 = 0;
    while (i < log2_n) : (i += 1) {
        r = (r << 1) | (x & 1);
        x >>= 1;
    }
    return r;
}

fn cyclicNtt(coeffs: []u64, q: u64, omega: u64, log2_n: u6) void {
    const n = coeffs.len;
    for (0..n) |i| {
        const j = bitReverse(i, log2_n);
        if (i < j) std.mem.swap(u64, &coeffs[i], &coeffs[j]);
    }
    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len >> 1;
        const w_step = modPow(omega, n / len, q);
        var start: usize = 0;
        while (start < n) : (start += len) {
            var w: u128 = 1;
            for (0..half) |j| {
                const u = coeffs[start + j];
                const v: u64 = @intCast((@as(u128, coeffs[start + j + half]) * w) % q);
                coeffs[start + j] = (u + v) % q;
                coeffs[start + j + half] = (u + q - v) % q;
                w = (w * w_step) % q;
            }
        }
    }
}

fn negacyclicNtt(coeffs: []u64, ring: Ring, inverse: bool) void {
    const q = ring.q;
    const omega = modPow(ring.psi, 2, q);
    if (!inverse) {
        var p: u128 = 1;
        for (coeffs) |*c| {
            c.* = @intCast((@as(u128, c.*) * p) % q);
            p = (p * ring.psi) % q;
        }
        cyclicNtt(coeffs, q, omega, ring.log2_n);
    } else {
        const omega_inv = modPow(omega, q - 2, q);
        const n_inv = modPow(ring.n, q - 2, q);
        const psi_inv = modPow(ring.psi, q - 2, q);
        cyclicNtt(coeffs, q, omega_inv, ring.log2_n);
        var p: u128 = n_inv;
        for (coeffs) |*c| {
            c.* = @intCast((@as(u128, c.*) * p) % q);
            p = (p * psi_inv) % q;
        }
    }
}

pub fn executeNtt(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!PrecompileOutput {
    if (input.len < 2) return error.InvalidInput;
    const ring: Ring = switch (input[0]) {
        0 => FALCON,
        1 => MLDSA,
        else => return error.InvalidInput,
    };
    const op = input[1];
    if (op > 1) return error.InvalidInput;
    if (input.len != 2 + ring.n * ring.elem_bytes) return error.InvalidInput;

    const gas_cost = NTT_BASE_GAS + @as(u64, @intCast(ring.n)) * NTT_PER_COEFF_GAS;
    if (gas_limit < gas_cost) return error.OutOfGas;

    var buf: [FALCON.n]u64 = undefined;
    const coeffs = buf[0..ring.n];
    for (0..ring.n) |i| {
        const off = 2 + i * ring.elem_bytes;
        const raw: u64 = if (ring.elem_bytes == 2)
            std.mem.readInt(u16, input[off..][0..2], .big)
        else
            std.mem.readInt(u32, input[off..][0..4], .big);
        if (raw >= ring.q) return error.InvalidInput;
        coeffs[i] = raw;
    }

    negacyclicNtt(coeffs, ring, op == 1);

    const out = try allocator.alloc(u8, ring.n * ring.elem_bytes);
    for (0..ring.n) |i| {
        const off = i * ring.elem_bytes;
        if (ring.elem_bytes == 2) {
            std.mem.writeInt(u16, out[off..][0..2], @intCast(coeffs[i]), .big);
        } else {
            std.mem.writeInt(u32, out[off..][0..4], @intCast(coeffs[i]), .big);
        }
    }
    return .{ .output = out, .gas_used = gas_cost, .success = true };
}

pub fn executeLeanSphincs(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
) anyerror!PrecompileOutput {
    const words: u64 = (@as(u64, input.len) + 31) / 32;
    const gas_cost = LEAN_SPHINCS_BASE_GAS +| (words *| LEAN_SPHINCS_PER_WORD_GAS);
    if (gas_limit < gas_cost) return error.OutOfGas;

    var ok = false;
    if (input.len >= 1 + lean_sphincs.PUBLIC_KEY_LENGTH) {
        const preset: ?lean_sphincs.Preset = switch (input[0]) {
            0 => .fast_128,
            1 => .small_128,
            else => null,
        };
        if (preset) |p| {
            const sig_len = p.params().sig_bytes;
            const header_len = 1 + lean_sphincs.PUBLIC_KEY_LENGTH + sig_len;
            if (input.len >= header_len) {
                const pk: *const [lean_sphincs.PUBLIC_KEY_LENGTH]u8 = input[1..33];
                const sig = input[33..header_len];
                const msg = input[header_len..];
                ok = lean_sphincs.verify(sig, msg, pk, p);
            }
        }
    }
    const out = try allocator.alloc(u8, 32);
    @memset(out, 0);
    out[31] = if (ok) 1 else 0;
    return .{ .output = out, .gas_used = gas_cost, .success = true };
}

pub const ntt_override = PrecompileOverride{
    .address = NTT_ADDRESS,
    .execute = executeNtt,
};

pub const lean_sphincs_override = PrecompileOverride{
    .address = LEAN_SPHINCS_ADDRESS,
    .execute = executeLeanSphincs,
};

pub const all_overrides = [_]PrecompileOverride{
    ntt_override,
    lean_sphincs_override,
};

test "NTT precompile negacyclic ring multiplication matches schoolbook for ML-DSA" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var a = @as([MLDSA.n]u64, @splat(0));
    var b = @as([MLDSA.n]u64, @splat(0));
    a[0] = 5;
    a[MLDSA.n - 1] = 100;
    b[0] = 7;
    b[MLDSA.n - 1] = 200;

    var expected = @as([MLDSA.n]u64, @splat(0));
    for (0..MLDSA.n) |i| {
        if (a[i] == 0) continue;
        for (0..MLDSA.n) |j| {
            if (b[j] == 0) continue;
            const p: u64 = @intCast((@as(u128, a[i]) * b[j]) % MLDSA.q);
            if (i + j < MLDSA.n) {
                expected[i + j] = (expected[i + j] + p) % MLDSA.q;
            } else {
                expected[i + j - MLDSA.n] = (expected[i + j - MLDSA.n] + MLDSA.q - p) % MLDSA.q;
            }
        }
    }

    var in_a = @as([2 + MLDSA.n * 4]u8, @splat(0));
    var in_b = @as([2 + MLDSA.n * 4]u8, @splat(0));
    in_a[0] = 1;
    in_b[0] = 1;
    for (0..MLDSA.n) |i| {
        std.mem.writeInt(u32, in_a[2 + i * 4 ..][0..4], @intCast(a[i]), .big);
        std.mem.writeInt(u32, in_b[2 + i * 4 ..][0..4], @intCast(b[i]), .big);
    }
    const na = try executeNtt(null, allocator, &in_a, 10_000);
    defer allocator.free(na.output);
    const nb = try executeNtt(null, allocator, &in_b, 10_000);
    defer allocator.free(nb.output);

    var in_inv = @as([2 + MLDSA.n * 4]u8, @splat(0));
    in_inv[0] = 1;
    in_inv[1] = 1;
    for (0..MLDSA.n) |i| {
        const va: u64 = std.mem.readInt(u32, na.output[i * 4 ..][0..4], .big);
        const vb: u64 = std.mem.readInt(u32, nb.output[i * 4 ..][0..4], .big);
        std.mem.writeInt(u32, in_inv[2 + i * 4 ..][0..4], @intCast((@as(u128, va) * vb) % MLDSA.q), .big);
    }
    const prod = try executeNtt(null, allocator, &in_inv, 10_000);
    defer allocator.free(prod.output);
    for (0..MLDSA.n) |i| {
        try testing.expectEqual(expected[i], std.mem.readInt(u32, prod.output[i * 4 ..][0..4], .big));
    }
}

test "LeanSphincs precompile verifies canonical 128-bit V2 signature" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var seed: [lean_sphincs.SEED_LENGTH]u8 = undefined;
    for (0..seed.len) |i| seed[i] = @intCast(i + 1);
    const kp = lean_sphincs.keyGenFromSeed(seed, .fast_128);
    const msg = "guillotine-mini lean sphincs v2 precompile";
    const sig = try lean_sphincs.sign(allocator, msg, &kp.secret_key, .fast_128, null);
    defer allocator.free(sig);

    const input = try allocator.alloc(u8, 1 + lean_sphincs.PUBLIC_KEY_LENGTH + sig.len + msg.len);
    defer allocator.free(input);
    input[0] = 0;
    @memcpy(input[1..33], &kp.public_key);
    @memcpy(input[33 .. 33 + sig.len], sig);
    @memcpy(input[33 + sig.len ..], msg);

    const res = try executeLeanSphincs(null, allocator, input, 500_000);
    defer allocator.free(res.output);
    try testing.expectEqual(@as(usize, 32), res.output.len);
    try testing.expectEqual(@as(u8, 1), res.output[31]);
}

test "NTT precompile Falcon roundtrip and strict input/gas validation" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Input too short, unknown ring, invalid op, wrong length, coeff >= q, and OOG.
    try testing.expectError(error.InvalidInput, executeNtt(null, allocator, &.{0}, 10_000));
    try testing.expectError(error.InvalidInput, executeNtt(null, allocator, &.{ 2, 0 }, 10_000));
    try testing.expectError(error.InvalidInput, executeNtt(null, allocator, &.{ 0, 2 }, 10_000));
    try testing.expectError(error.InvalidInput, executeNtt(null, allocator, &.{ 0, 0, 0, 1 }, 10_000));

    var falcon_in = @as([2 + FALCON.n * 2]u8, @splat(0));
    falcon_in[0] = 0; // Falcon ring
    falcon_in[1] = 0; // forward NTT
    std.mem.writeInt(u16, falcon_in[2..4], 1234, .big);
    std.mem.writeInt(u16, falcon_in[4..6], 12288, .big); // q - 1 (valid max coeff)

    // Exact gas boundary: NTT_BASE_GAS + 512 = 1112
    try testing.expectError(error.OutOfGas, executeNtt(null, allocator, &falcon_in, 1111));
    const fwd = try executeNtt(null, allocator, &falcon_in, 1112);
    defer allocator.free(fwd.output);
    try testing.expectEqual(@as(u64, 1112), fwd.gas_used);

    // Inverse NTT recovers original polynomial verbatim.
    var falcon_inv = @as([2 + FALCON.n * 2]u8, @splat(0));
    falcon_inv[0] = 0;
    falcon_inv[1] = 1;
    @memcpy(falcon_inv[2..], fwd.output);
    const back = try executeNtt(null, allocator, &falcon_inv, 1112);
    defer allocator.free(back.output);
    try testing.expectEqualSlices(u8, falcon_in[2..], back.output);

    // Coefficient equal to q (12289) must fail with InvalidInput.
    std.mem.writeInt(u16, falcon_in[2..4], 12289, .big);
    try testing.expectError(error.InvalidInput, executeNtt(null, allocator, &falcon_in, 10_000));
}

test "LeanSphincs precompile OOG and invalid/truncated inputs return zero word" {
    const testing = std.testing;
    const allocator = testing.allocator;

    try testing.expectError(error.OutOfGas, executeLeanSphincs(null, allocator, &.{}, LEAN_SPHINCS_BASE_GAS - 1));

    // Short / unknown-preset inputs succeed with 32-byte zero output (ok = false).
    for ([_][]const u8{ &.{}, &.{0}, &.{ 99, 0, 1, 2 } }) |bad_in| {
        const res = try executeLeanSphincs(null, allocator, bad_in, 500_000);
        defer allocator.free(res.output);
        try testing.expect(res.success);
        try testing.expectEqual(@as(usize, 32), res.output.len);
        try testing.expectEqual(@as(u8, 0), res.output[31]);
    }
}
