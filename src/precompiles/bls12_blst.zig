//! EIP-2537 BLS12-381 and EIP-4844 KZG point evaluation primitives implemented
//! directly over `blst` (`libblst.a`) with zero Rust or `c-kzg` dependencies.
const std = @import("std");
const blst = @import("blst_c").blst;

pub const Error = error{
    InvalidInput,
    InvalidPoint,
    InvalidScalar,
    ComputationFailed,
};

pub const FP_SIZE: usize = 64;
pub const G1_SIZE: usize = 128;
pub const G2_SIZE: usize = 256;
pub const SCALAR_SIZE: usize = 32;
pub const SCALAR_BITS: usize = 256;
pub const G1_MSM_PAIR_SIZE: usize = G1_SIZE + SCALAR_SIZE;
pub const G2_MSM_PAIR_SIZE: usize = G2_SIZE + SCALAR_SIZE;
pub const PAIRING_PAIR_SIZE: usize = G1_SIZE + G2_SIZE;

const FP_PADDING: usize = 16;
const PAIRING_CHUNK: usize = 8;

const MODULUS: u384 =
    0x1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f6241eabfffeb153ffffb9feffffffffaaab;

const Limbs = [6]u64;

const MODULUS_LIMBS: Limbs = blk: {
    var limbs: Limbs = undefined;
    for (&limbs, 0..) |*limb, idx| {
        limb.* = @truncate(MODULUS >> (64 * @as(u9, @intCast(idx))));
    }
    break :blk limbs;
};

fn belowModulus(limbs: *const Limbs) bool {
    var idx: usize = limbs.len;
    while (idx > 0) {
        idx -= 1;
        if (limbs[idx] != MODULUS_LIMBS[idx]) return limbs[idx] < MODULUS_LIMBS[idx];
    }
    return false;
}

fn isZero(bytes: []const u8) bool {
    var acc: u8 = 0;
    for (bytes) |b| acc |= b;
    return acc == 0;
}

fn readFp(out: *blst.blst_fp, bytes: *const [FP_SIZE]u8) Error!void {
    if (!isZero(bytes[0..FP_PADDING])) return Error.InvalidPoint;
    var limbs: Limbs = undefined;
    for (&limbs, 0..) |*limb, idx| {
        limb.* = std.mem.readInt(u64, bytes[FP_SIZE - 8 * (idx + 1) ..][0..8], .big);
    }
    if (!belowModulus(&limbs)) return Error.InvalidPoint;
    blst.blst_fp_from_uint64(out, &limbs);
}

fn writeFp(out: *[FP_SIZE]u8, value: *const blst.blst_fp) void {
    var limbs: Limbs = undefined;
    blst.blst_uint64_from_fp(&limbs, value);
    @memset(out[0..FP_PADDING], 0);
    for (limbs, 0..) |limb, idx| {
        std.mem.writeInt(u64, out[FP_SIZE - 8 * (idx + 1) ..][0..8], limb, .big);
    }
}

const Membership = enum { curve, subgroup };

fn readG1(out: *blst.blst_p1_affine, bytes: *const [G1_SIZE]u8, comptime check: Membership) Error!bool {
    try readFp(&out.x, bytes[0..64]);
    try readFp(&out.y, bytes[64..128]);
    if (isZero(bytes)) return true;
    if (!blst.blst_p1_affine_on_curve(out)) return Error.InvalidPoint;
    if (check == .subgroup and !blst.blst_p1_affine_in_g1(out)) return Error.InvalidPoint;
    return false;
}

fn readG2(out: *blst.blst_p2_affine, bytes: *const [G2_SIZE]u8, comptime check: Membership) Error!bool {
    try readFp(&out.x.fp[0], bytes[0..64]);
    try readFp(&out.x.fp[1], bytes[64..128]);
    try readFp(&out.y.fp[0], bytes[128..192]);
    try readFp(&out.y.fp[1], bytes[192..256]);
    if (isZero(bytes)) return true;
    if (!blst.blst_p2_affine_on_curve(out)) return Error.InvalidPoint;
    if (check == .subgroup and !blst.blst_p2_affine_in_g2(out)) return Error.InvalidPoint;
    return false;
}

fn writeG1(out: *[G1_SIZE]u8, point: *const blst.blst_p1) void {
    if (blst.blst_p1_is_inf(point)) {
        @memset(out, 0);
        return;
    }
    var affine: blst.blst_p1_affine = undefined;
    blst.blst_p1_to_affine(&affine, point);
    writeFp(out[0..64], &affine.x);
    writeFp(out[64..128], &affine.y);
}

fn writeG2(out: *[G2_SIZE]u8, point: *const blst.blst_p2) void {
    if (blst.blst_p2_is_inf(point)) {
        @memset(out, 0);
        return;
    }
    var affine: blst.blst_p2_affine = undefined;
    blst.blst_p2_to_affine(&affine, point);
    writeFp(out[0..64], &affine.x.fp[0]);
    writeFp(out[64..128], &affine.x.fp[1]);
    writeFp(out[128..192], &affine.y.fp[0]);
    writeFp(out[192..256], &affine.y.fp[1]);
}

fn readScalar(out: *[SCALAR_SIZE]u8, bytes: *const [SCALAR_SIZE]u8) void {
    for (out, 0..) |*byte, idx| byte.* = bytes[SCALAR_SIZE - 1 - idx];
}

pub fn g1Add(input: []const u8, output: []u8) Error!void {
    if (input.len != 2 * G1_SIZE or output.len < G1_SIZE) return Error.InvalidInput;
    var first: blst.blst_p1_affine = undefined;
    var second: blst.blst_p1_affine = undefined;
    _ = try readG1(&first, input[0..G1_SIZE], .curve);
    _ = try readG1(&second, input[G1_SIZE..][0..G1_SIZE], .curve);

    var sum: blst.blst_p1 = undefined;
    blst.blst_p1_from_affine(&sum, &first);
    blst.blst_p1_add_or_double_affine(&sum, &sum, &second);
    writeG1(output[0..G1_SIZE], &sum);
}

pub fn g2Add(input: []const u8, output: []u8) Error!void {
    if (input.len != 2 * G2_SIZE or output.len < G2_SIZE) return Error.InvalidInput;
    var first: blst.blst_p2_affine = undefined;
    var second: blst.blst_p2_affine = undefined;
    _ = try readG2(&first, input[0..G2_SIZE], .curve);
    _ = try readG2(&second, input[G2_SIZE..][0..G2_SIZE], .curve);

    var sum: blst.blst_p2 = undefined;
    blst.blst_p2_from_affine(&sum, &first);
    blst.blst_p2_add_or_double_affine(&sum, &sum, &second);
    writeG2(output[0..G2_SIZE], &sum);
}

fn Group(comptime g: enum { g1, g2 }) type {
    return struct {
        const POINT_SIZE = if (g == .g1) G1_SIZE else G2_SIZE;
        const PAIR_SIZE = POINT_SIZE + SCALAR_SIZE;
        const Affine = if (g == .g1) blst.blst_p1_affine else blst.blst_p2_affine;
        const Point = if (g == .g1) blst.blst_p1 else blst.blst_p2;
        const read = if (g == .g1) readG1 else readG2;
        const write = if (g == .g1) writeG1 else writeG2;
        const fromAffine = if (g == .g1) blst.blst_p1_from_affine else blst.blst_p2_from_affine;
        const mult = if (g == .g1) blst.blst_p1_mult else blst.blst_p2_mult;
        const pippenger = if (g == .g1) blst.blst_p1s_mult_pippenger else blst.blst_p2s_mult_pippenger;
        const scratchSize = if (g == .g1)
            blst.blst_p1s_mult_pippenger_scratch_sizeof
        else
            blst.blst_p2s_mult_pippenger_scratch_sizeof;

        fn msm(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error!void {
            if (input.len == 0 or input.len % PAIR_SIZE != 0) return Error.InvalidInput;
            if (output.len < POINT_SIZE) return Error.InvalidInput;
            const pairs = input.len / PAIR_SIZE;

            const points = allocator.alloc(Affine, pairs) catch return Error.ComputationFailed;
            defer allocator.free(points);
            const scalars = allocator.alloc([SCALAR_SIZE]u8, pairs) catch return Error.ComputationFailed;
            defer allocator.free(scalars);

            var kept: usize = 0;
            for (0..pairs) |idx| {
                const pair = input[idx * PAIR_SIZE ..][0..PAIR_SIZE];
                const infinity = try read(&points[kept], pair[0..POINT_SIZE], .subgroup);
                const scalar = pair[POINT_SIZE..PAIR_SIZE];
                if (infinity or isZero(scalar)) continue;
                readScalar(&scalars[kept], scalar);
                kept += 1;
            }

            var result: Point = undefined;
            switch (kept) {
                0 => @memset(std.mem.asBytes(&result), 0),
                1 => {
                    var base: Point = undefined;
                    fromAffine(&base, &points[0]);
                    mult(&result, &base, &scalars[0], SCALAR_BITS);
                },
                else => {
                    const words = (scratchSize(kept) + @sizeOf(blst.limb_t) - 1) / @sizeOf(blst.limb_t);
                    const scratch = allocator.alloc(blst.limb_t, words) catch return Error.ComputationFailed;
                    defer allocator.free(scratch);
                    const point_list = [2]?*const Affine{ &points[0], null };
                    const scalar_list = [2]?*const u8{ &scalars[0][0], null };
                    pippenger(&result, &point_list, kept, &scalar_list, SCALAR_BITS, scratch.ptr);
                },
            }
            write(output[0..POINT_SIZE], &result);
        }
    };
}

pub fn g1Msm(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error!void {
    return Group(.g1).msm(allocator, input, output);
}

pub fn g2Msm(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error!void {
    return Group(.g2).msm(allocator, input, output);
}

pub fn pairingCheck(input: []const u8) Error!bool {
    if (input.len == 0 or input.len % PAIRING_PAIR_SIZE != 0) return Error.InvalidInput;
    const pairs = input.len / PAIRING_PAIR_SIZE;

    var g1s: [PAIRING_CHUNK]blst.blst_p1_affine = undefined;
    var g2s: [PAIRING_CHUNK]blst.blst_p2_affine = undefined;
    const g1_list = [2]?*const blst.blst_p1_affine{ &g1s[0], null };
    const g2_list = [2]?*const blst.blst_p2_affine{ &g2s[0], null };
    var product: blst.blst_fp12 = undefined;
    var started = false;
    var held: usize = 0;

    for (0..pairs) |idx| {
        const pair = input[idx * PAIRING_PAIR_SIZE ..][0..PAIRING_PAIR_SIZE];
        const g1_inf = try readG1(&g1s[held], pair[0..G1_SIZE], .subgroup);
        const g2_inf = try readG2(&g2s[held], pair[G1_SIZE..PAIRING_PAIR_SIZE], .subgroup);
        if (!g1_inf and !g2_inf) held += 1;
        if (held < PAIRING_CHUNK and idx + 1 < pairs) continue;
        if (held == 0) continue;

        var loop: blst.blst_fp12 = undefined;
        blst.blst_miller_loop_n(&loop, &g2_list, &g1_list, held);
        if (started) {
            blst.blst_fp12_mul(&product, &product, &loop);
        } else {
            product = loop;
            started = true;
        }
        held = 0;
    }
    if (!started) return true;

    var result: blst.blst_fp12 = undefined;
    blst.blst_final_exp(&result, &product);
    return blst.blst_fp12_is_one(&result);
}

pub fn mapFpToG1(input: []const u8, output: []u8) Error!void {
    if (input.len != FP_SIZE or output.len != G1_SIZE) return Error.InvalidInput;
    var element: blst.blst_fp = undefined;
    try readFp(&element, input[0..FP_SIZE]);

    var point: blst.blst_p1 = undefined;
    blst.blst_map_to_g1(&point, &element, null);
    writeG1(output[0..G1_SIZE], &point);
}

pub fn mapFp2ToG2(input: []const u8, output: []u8) Error!void {
    if (input.len != 2 * FP_SIZE or output.len != G2_SIZE) return Error.InvalidInput;
    var element: blst.blst_fp2 = undefined;
    try readFp(&element.fp[0], input[0..FP_SIZE]);
    try readFp(&element.fp[1], input[FP_SIZE..][0..FP_SIZE]);

    var point: blst.blst_p2 = undefined;
    blst.blst_map_to_g2(&point, &element, null);
    writeG2(output[0..G2_SIZE], &point);
}

/// Canonical Ethereum Mainnet KZG Ceremony `g2_monomial[1]` = `[\tau]_2` (96-byte compressed G2).
/// EIP-4844 `verify_kzg_proof` only ever needs this single G2 element from the trusted setup.
const KZG_G2_TAU: [96]u8 = .{
    0xb5, 0xbf, 0xd7, 0xdd, 0x8c, 0xde, 0xb1, 0x28, 0x84, 0x3b, 0xc2, 0x87, 0x23, 0x0a, 0xf3, 0x89,
    0x26, 0x18, 0x70, 0x75, 0xcb, 0xfb, 0xef, 0xa8, 0x10, 0x09, 0xa2, 0xce, 0x61, 0x5a, 0xc5, 0x3d,
    0x29, 0x14, 0xe5, 0x87, 0x0c, 0xb4, 0x52, 0xd2, 0xaf, 0xaa, 0xab, 0x24, 0xf3, 0x49, 0x9f, 0x72,
    0x18, 0x5c, 0xbf, 0xee, 0x53, 0x49, 0x27, 0x14, 0x73, 0x44, 0x29, 0xb7, 0xb3, 0x86, 0x08, 0xe2,
    0x39, 0x26, 0xc9, 0x11, 0xcc, 0xec, 0xea, 0xc9, 0xa3, 0x68, 0x51, 0x47, 0x7b, 0xa4, 0xc6, 0x0b,
    0x08, 0x70, 0x41, 0xde, 0x62, 0x10, 0x00, 0xed, 0xc9, 0x8e, 0xda, 0xda, 0x20, 0xc1, 0xde, 0xf2,
};

fn validateKzgG1(out: *blst.blst_p1, bytes: *const [48]u8) Error!void {
    var affine: blst.blst_p1_affine = undefined;
    if (blst.blst_p1_uncompress(&affine, bytes) != blst.BLST_SUCCESS) return Error.InvalidPoint;
    blst.blst_p1_from_affine(out, &affine);
    if (blst.blst_p1_is_inf(out)) return;
    if (!blst.blst_p1_in_g1(out)) return Error.InvalidPoint;
}

fn readKzgScalar(out: *blst.blst_scalar, bytes: *const [32]u8) Error!void {
    blst.blst_scalar_from_bendian(out, bytes);
    if (!blst.blst_scalar_fr_check(out)) return Error.InvalidScalar;
}

/// EIP-4844 `verify_kzg_proof`: verifies `e(C - [y]_1, G2) == e(proof, [\tau]_2 - [z]_2)`.
pub fn verifyKzgProof(
    commitment_bytes: *const [48]u8,
    z_bytes: *const [32]u8,
    y_bytes: *const [32]u8,
    proof_bytes: *const [48]u8,
) Error!bool {
    var commitment: blst.blst_p1 = undefined;
    var proof: blst.blst_p1 = undefined;
    var z_scalar: blst.blst_scalar = undefined;
    var y_scalar: blst.blst_scalar = undefined;
    try validateKzgG1(&commitment, commitment_bytes);
    try readKzgScalar(&z_scalar, z_bytes);
    try readKzgScalar(&y_scalar, y_bytes);
    try validateKzgG1(&proof, proof_bytes);

    var tau_aff: blst.blst_p2_affine = undefined;
    if (blst.blst_p2_uncompress(&tau_aff, &KZG_G2_TAU) != blst.BLST_SUCCESS) return Error.ComputationFailed;
    var tau: blst.blst_p2 = undefined;
    blst.blst_p2_from_affine(&tau, &tau_aff);

    var z_g2: blst.blst_p2 = undefined;
    blst.blst_p2_mult(&z_g2, blst.blst_p2_generator(), &z_scalar.b, 255);
    blst.blst_p2_cneg(&z_g2, true);
    var x_minus_z: blst.blst_p2 = undefined;
    blst.blst_p2_add_or_double(&x_minus_z, &tau, &z_g2);

    var y_g1: blst.blst_p1 = undefined;
    blst.blst_p1_mult(&y_g1, blst.blst_p1_generator(), &y_scalar.b, 255);
    blst.blst_p1_cneg(&y_g1, true);
    var p_minus_y: blst.blst_p1 = undefined;
    blst.blst_p1_add_or_double(&p_minus_y, &commitment, &y_g1);
    blst.blst_p1_cneg(&p_minus_y, true);

    var aa1: blst.blst_p1_affine = undefined;
    var bb1: blst.blst_p1_affine = undefined;
    var bb2: blst.blst_p2_affine = undefined;
    blst.blst_p1_to_affine(&aa1, &p_minus_y);
    blst.blst_p1_to_affine(&bb1, &proof);
    blst.blst_p2_to_affine(&bb2, &x_minus_z);

    var loop0: blst.blst_fp12 = undefined;
    var loop1: blst.blst_fp12 = undefined;
    var gt: blst.blst_fp12 = undefined;
    blst.blst_miller_loop(&loop0, blst.blst_p2_affine_generator(), &aa1);
    blst.blst_miller_loop(&loop1, &bb2, &bb1);
    blst.blst_fp12_mul(&gt, &loop0, &loop1);
    blst.blst_final_exp(&gt, &gt);
    return blst.blst_fp12_is_one(&gt);
}

test "bls12_blst: infinity identity operations and KZG verification" {
    const inf_g1 = @as([2 * G1_SIZE]u8, @splat(0));
    var out_g1: [G1_SIZE]u8 = undefined;
    try g1Add(&inf_g1, &out_g1);
    try std.testing.expect(isZero(&out_g1));

    const inf_pair = @as([PAIRING_PAIR_SIZE]u8, @splat(0));
    try std.testing.expect(try pairingCheck(&inf_pair));

    // Constant zero polynomial p(x) = 0: commitment = proof = G1_INF, y = 0, z = 42.
    var g1_inf = @as([48]u8, @splat(0));
    g1_inf[0] = 0xc0;
    var z_val = @as([32]u8, @splat(0));
    z_val[31] = 42;
    const zero_scalar = @as([32]u8, @splat(0));
    try std.testing.expect(try verifyKzgProof(&g1_inf, &z_val, &zero_scalar, &g1_inf));

    // Wrong evaluation y = 1 for zero polynomial must reject.
    var one_scalar = @as([32]u8, @splat(0));
    one_scalar[31] = 1;
    try std.testing.expect(!(try verifyKzgProof(&g1_inf, &z_val, &one_scalar, &g1_inf)));
}
