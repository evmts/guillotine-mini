//! Unified precompile dispatcher for guillotine-mini.
//! Routes 0x01..0x0A and 0x100 to Voltaire's pure-Zig / c-kzg precompiles and
//! routes EIP-2537 BLS12-381 (0x0B..0x11) directly to `bls12_blst` over `libblst.a`
//! so zero Rust `ark-bls12-381` / `dlmalloc` symbols are linked into native or WASM builds.
const std = @import("std");
const primitives = @import("voltaire");
const builtins = @import("builtins");
const crypto = @import("crypto");
const bls = @import("bls12_blst.zig");

pub const PrecompileError = builtins.PrecompileError;
pub const PrecompileResult = builtins.PrecompileResult;
pub const isPrecompile = builtins.isPrecompile;

/// 0x01: ECRECOVER implemented with pure-Zig secp256k1 + `std.crypto.hash.sha3.Keccak256`
/// so native builds never pull in Voltaire's Rust `keccak_asm` / `libcrypto_wrappers.a`.
pub const ecrecover = struct {
    pub const GAS: u64 = 3000;

    pub fn execute(
        allocator: std.mem.Allocator,
        input: []const u8,
        gas_limit: u64,
    ) PrecompileError!PrecompileResult {
        if (gas_limit < GAS) return error.OutOfGas;
        var input_buf: [128]u8 = @as([128]u8, @splat(0));
        const copy_len = @min(input.len, 128);
        @memcpy(input_buf[0..copy_len], input[0..copy_len]);
        var v_valid = input_buf[63] == 27 or input_buf[63] == 28;
        for (input_buf[32..63]) |byte| {
            if (byte != 0) v_valid = false;
        }
        if (!v_valid) return .{ .output = try allocator.alloc(u8, 0), .gas_used = GAS };
        const pubkey = crypto.secp256k1.recoverPubkeyAllowHighS(
            input_buf[0..32],
            input_buf[64..96],
            input_buf[96..128],
            input_buf[63],
        ) catch return .{ .output = try allocator.alloc(u8, 0), .gas_used = GAS };
        var hash_output: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(&pubkey, &hash_output, .{});
        const output = try allocator.alloc(u8, 32);
        @memset(output[0..12], 0);
        @memcpy(output[12..32], hash_output[12..32]);
        return .{ .output = output, .gas_used = GAS };
    }
};
pub const sha256 = builtins.sha256;
pub const ripemd160 = builtins.ripemd160;
pub const identity = builtins.identity;
pub const modexp = builtins.modexp;
pub const bn254_add = builtins.bn254_add;
pub const bn254_mul = @import("bn254_mul.zig");
pub const bn254_pairing = builtins.bn254_pairing;
pub const blake2f = builtins.blake2f;
pub const p256verify = builtins.p256verify;
pub const kzg_builtin_setup = true;

/// 0x0A: EIP-4844 KZG POINT_EVALUATION over `blst` with canonical 96-byte `[\tau]_2`.
pub const point_evaluation = struct {
    pub const GAS: u64 = 50000;
    const BLS_MODULUS = [_]u8{
        0x73, 0xed, 0xa7, 0x53, 0x29, 0x9d, 0x7d, 0x48,
        0x33, 0x39, 0xd8, 0x08, 0x09, 0xa1, 0xd8, 0x05,
        0x53, 0xbd, 0xa4, 0x02, 0xff, 0xfe, 0x5b, 0xfe,
        0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01,
    };

    pub fn execute(
        allocator: std.mem.Allocator,
        input: []const u8,
        gas_limit: u64,
    ) PrecompileError!PrecompileResult {
        if (gas_limit < GAS) return error.OutOfGas;
        if (input.len != 192) return error.InvalidInput;

        const versioned_hash = input[0..32];
        const z = input[32..64];
        const y = input[64..96];
        const commitment = input[96..144];
        const proof = input[144..192];

        var computed_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(commitment, &computed_hash, .{});
        computed_hash[0] = 0x01;
        if (!std.mem.eql(u8, versioned_hash, &computed_hash)) return error.InvalidInput;

        const valid = bls.verifyKzgProof(commitment, z, y, proof) catch return error.InvalidInput;
        if (!valid) return error.InvalidInput;

        const output = try allocator.alloc(u8, 64);
        @memset(output[0..32], 0);
        output[30] = 0x10;
        @memcpy(output[32..64], &BLS_MODULUS);
        return .{ .output = output, .gas_used = GAS };
    }
};

const G1_DISCOUNT_TABLE = [128]u16{
    1000, 949, 848, 797, 764, 750, 738, 728, 719, 712, 705, 698, 692, 687, 682, 677,
    673,  669, 665, 661, 658, 654, 651, 648, 645, 642, 640, 637, 635, 632, 630, 627,
    625,  623, 621, 619, 617, 615, 613, 611, 609, 608, 606, 604, 603, 601, 599, 598,
    596,  595, 593, 592, 591, 589, 588, 586, 585, 584, 582, 581, 580, 579, 577, 576,
    575,  574, 573, 572, 570, 569, 568, 567, 566, 565, 564, 563, 562, 561, 560, 559,
    558,  557, 556, 555, 554, 553, 552, 551, 550, 549, 548, 547, 547, 546, 545, 544,
    543,  542, 541, 540, 540, 539, 538, 537, 536, 536, 535, 534, 533, 532, 532, 531,
    530,  529, 528, 528, 527, 526, 525, 525, 524, 523, 522, 522, 521, 520, 520, 519,
};

const G2_DISCOUNT_TABLE = [128]u16{
    1000, 1000, 923, 884, 855, 832, 812, 796, 782, 770, 759, 749, 740, 732, 724, 717,
    711,  704,  699, 693, 688, 683, 679, 674, 670, 666, 663, 659, 655, 652, 649, 646,
    643,  640,  637, 634, 632, 629, 627, 624, 622, 620, 618, 615, 613, 611, 609, 607,
    606,  604,  602, 600, 598, 597, 595, 593, 592, 590, 589, 587, 586, 584, 583, 582,
    580,  579,  578, 576, 575, 574, 573, 571, 570, 569, 568, 567, 566, 565, 563, 562,
    561,  560,  559, 558, 557, 556, 555, 554, 553, 552, 552, 551, 550, 549, 548, 547,
    546,  545,  545, 544, 543, 542, 541, 541, 540, 539, 538, 537, 537, 536, 535, 535,
    534,  533,  532, 532, 531, 530, 530, 529, 528, 528, 527, 526, 526, 525, 524, 524,
};

fn msmGas(k: usize, base: u64, table: *const [128]u16) u64 {
    if (k == 0) return 0;
    const disc: u64 = table[@min(k, table.len) - 1];
    const k64: u64 = std.math.cast(u64, k) orelse return std.math.maxInt(u64);
    const scaled = std.math.mul(u64, k64, base) catch return std.math.maxInt(u64);
    const total = std.math.mul(u64, scaled, disc) catch return std.math.maxInt(u64);
    return total / 1000;
}

fn mapBlsError(err: bls.Error, fallback: PrecompileError) PrecompileError {
    return switch (err) {
        error.InvalidInput, error.InvalidScalar => error.InvalidInput,
        error.InvalidPoint => fallback,
        error.ComputationFailed => error.OutOfMemory,
    };
}

pub const bls12_g1_add = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (gas_limit < 375) return error.OutOfGas;
        if (input.len != 256) return error.InvalidInput;
        const output = try allocator.alloc(u8, 128);
        errdefer allocator.free(output);
        bls.g1Add(input, output) catch |err| return mapBlsError(err, error.InvalidPoint);
        return .{ .output = output, .gas_used = 375 };
    }
};

pub const bls12_g1_msm = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (input.len == 0 or input.len % 160 != 0) return error.InvalidInput;
        const gas_cost = msmGas(input.len / 160, 12000, &G1_DISCOUNT_TABLE);
        if (gas_limit < gas_cost) return error.OutOfGas;
        const output = try allocator.alloc(u8, 128);
        errdefer allocator.free(output);
        bls.g1Msm(allocator, input, output) catch |err| return mapBlsError(err, error.InvalidPoint);
        return .{ .output = output, .gas_used = gas_cost };
    }
};

pub const bls12_g2_add = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (gas_limit < 600) return error.OutOfGas;
        if (input.len != 512) return error.InvalidInput;
        const output = try allocator.alloc(u8, 256);
        errdefer allocator.free(output);
        bls.g2Add(input, output) catch |err| return mapBlsError(err, error.InvalidPoint);
        return .{ .output = output, .gas_used = 600 };
    }
};

pub const bls12_g2_msm = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (input.len == 0 or input.len % 288 != 0) return error.InvalidInput;
        const gas_cost = msmGas(input.len / 288, 22500, &G2_DISCOUNT_TABLE);
        if (gas_limit < gas_cost) return error.OutOfGas;
        const output = try allocator.alloc(u8, 256);
        errdefer allocator.free(output);
        bls.g2Msm(allocator, input, output) catch |err| return mapBlsError(err, error.InvalidPoint);
        return .{ .output = output, .gas_used = gas_cost };
    }
};

pub const bls12_pairing = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (input.len == 0 or input.len % 384 != 0) return error.InvalidInput;
        const k: u64 = @intCast(input.len / 384);
        const gas_cost = 37700 +| (32600 *| k);
        if (gas_limit < gas_cost) return error.OutOfGas;
        const output = try allocator.alloc(u8, 32);
        errdefer allocator.free(output);
        @memset(output, 0);
        const ok = bls.pairingCheck(input) catch |err| return mapBlsError(err, error.InvalidPairing);
        if (ok) output[31] = 1;
        return .{ .output = output, .gas_used = gas_cost };
    }
};

pub const bls12_map_fp_to_g1 = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (gas_limit < 5500) return error.OutOfGas;
        if (input.len != 64) return error.InvalidInput;
        const output = try allocator.alloc(u8, 128);
        errdefer allocator.free(output);
        bls.mapFpToG1(input, output) catch |err| return mapBlsError(err, error.InvalidPoint);
        return .{ .output = output, .gas_used = 5500 };
    }
};

pub const bls12_map_fp2_to_g2 = struct {
    pub fn execute(allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) PrecompileError!PrecompileResult {
        if (gas_limit < 23800) return error.OutOfGas;
        if (input.len != 128) return error.InvalidInput;
        const output = try allocator.alloc(u8, 256);
        errdefer allocator.free(output);
        bls.mapFp2ToG2(input, output) catch |err| return mapBlsError(err, error.InvalidPoint);
        return .{ .output = output, .gas_used = 23800 };
    }
};

pub fn execute(
    allocator: std.mem.Allocator,
    address: primitives.Address,
    input: []const u8,
    gas_limit: u64,
    hardfork: primitives.Hardfork,
) PrecompileError!PrecompileResult {
    if (!isPrecompile(address, hardfork)) return error.InvalidInput;
    return switch (address.toU256()) {
        0x01 => ecrecover.execute(allocator, input, gas_limit),
        0x02 => sha256.execute(allocator, input, gas_limit),
        0x03 => ripemd160.execute(allocator, input, gas_limit),
        0x04 => identity.execute(allocator, input, gas_limit),
        0x05 => modexp.execute(allocator, input, gas_limit, hardfork),
        0x06 => bn254_add.executeWithHardfork(allocator, input, gas_limit, hardfork),
        0x07 => bn254_mul.executeWithHardfork(allocator, input, gas_limit, hardfork),
        0x08 => bn254_pairing.executeWithHardfork(allocator, input, gas_limit, hardfork),
        0x09 => blake2f.execute(allocator, input, gas_limit),
        0x0a => point_evaluation.execute(allocator, input, gas_limit),
        0x0b => bls12_g1_add.execute(allocator, input, gas_limit),
        0x0c => bls12_g1_msm.execute(allocator, input, gas_limit),
        0x0d => bls12_g2_add.execute(allocator, input, gas_limit),
        0x0e => bls12_g2_msm.execute(allocator, input, gas_limit),
        0x0f => bls12_pairing.execute(allocator, input, gas_limit),
        0x10 => bls12_map_fp_to_g1.execute(allocator, input, gas_limit),
        0x11 => bls12_map_fp2_to_g2.execute(allocator, input, gas_limit),
        0x100 => p256verify.execute(allocator, input, gas_limit),
        else => error.InvalidInput,
    };
}

test {
    _ = bls;
    _ = bn254_mul;
}

test "dispatch: gas check and identity precompile" {
    const res = try execute(std.testing.allocator, primitives.Address.fromU256(0x04), "hi", 1000, .OSAKA);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqualStrings("hi", res.output);
    try std.testing.expectEqual(@as(u64, 18), res.gas_used);
}
