//! BN254 multiplication (0x07) that cannot crash on the pinned Voltaire.
//!
//! Voltaire splits a scalar into two halves and casts both to unsigned. For
//! some scalars the second half is negative. The cast then panics in Debug and
//! ReleaseSafe. It is undefined behavior in other modes, where every tested
//! result was still correct. Random scalars almost never do this, but anyone
//! can construct one.
//!
//! Voltaire fixed the split in e6a88be7. Delete this file, and call
//! `builtins.bn254_mul` again, once the pin includes that commit.
const std = @import("std");
const builtins = @import("builtins");
const Hardfork = @import("voltaire").Hardfork;

const FP_MOD: u256 = 0x30644e72e131a029b85045b68181585d97816a916871ca8d3c208c16d87cfd47;
const FR_MOD: u256 = 0x30644e72e131a029b85045b68181585d2833e84879b9709143e1f593f0000001;
/// The `y` coordinates of Voltaire's two lattice vectors.
const LATTICE_Y1 = 147946756881789319000765030803803410728;
const LATTICE_Y2 = 9931322734385697763;
/// The second half is `f1 * LATTICE_Y1 - f2 * LATTICE_Y2`, where `f1` is
/// `residue / FR_MOD` and `f2 < 1`. It is negative only below this residue.
const NEGATIVE_BELOW: u256 = @as(u512, FR_MOD) * LATTICE_Y2 / LATTICE_Y1 + 1;

/// `scalar * factor % FR_MOD` for any scalar, by double-and-add. A wide division
/// would push `precompile-07.wasm` over its size budget.
noinline fn mulMod(scalar: u256, factor: u64) u256 {
    var result: u256 = 0;
    var bits = scalar;
    for (0..256) |_| {
        // Both addends are below FR_MOD < 2^254, so the sum cannot overflow.
        inline for (.{ result, if (bits >> 255 != 0) factor else 0 }) |addend| {
            result += addend;
            if (result >= FR_MOD) result -= FR_MOD;
        }
        bits <<= 1;
    }
    return result;
}

/// Replace `s * P` with the equal `(FR_MOD - s) * -P` when the half of `s` can
/// be negative. The residue of `FR_MOD - s` is then close to `FR_MOD`, so its
/// half is positive. A zero scalar becomes `FR_MOD`, which also gives infinity.
fn avoidNegativeHalf(input: *[96]u8) void {
    const scalar = std.mem.readInt(u256, input[64..96], .big);
    if (mulMod(scalar, LATTICE_Y2) >= NEGATIVE_BELOW) return;
    std.mem.writeInt(u256, input[64..96], FR_MOD - mulMod(scalar, 1), .big);
    // Infinity (y = 0) is its own negation, and an invalid y must stay invalid.
    const y = std.mem.readInt(u256, input[32..64], .big);
    if (y != 0 and y < FP_MOD) std.mem.writeInt(u256, input[32..64], FP_MOD - y, .big);
}

pub fn executeWithHardfork(
    allocator: std.mem.Allocator,
    input: []const u8,
    gas_limit: u64,
    hardfork: Hardfork,
) builtins.PrecompileError!builtins.PrecompileResult {
    var padded: [96]u8 = @splat(0);
    const len = @min(input.len, padded.len);
    @memcpy(padded[0..len], input[0..len]);
    avoidNegativeHalf(&padded);
    return builtins.bn254_mul.executeWithHardfork(allocator, &padded, gas_limit, hardfork);
}

fn pointAndScalar(x: u256, y: u256, scalar: u256) [96]u8 {
    var input: [96]u8 = undefined;
    std.mem.writeInt(u256, input[0..32], x, .big);
    std.mem.writeInt(u256, input[32..64], y, .big);
    std.mem.writeInt(u256, input[64..96], scalar, .big);
    return input;
}

test "BN254 mulMod matches wide division" {
    var prng: std.Random.DefaultPrng = .init(0x254);
    for (0..1_000) |i| {
        const edges = [_]u256{ 0, 1, FR_MOD - 1, FR_MOD, FR_MOD + 1, 5 * FR_MOD, std.math.maxInt(u256) };
        const scalar = if (i < edges.len) edges[i] else prng.random().int(u256);
        for ([_]u64{ 1, LATTICE_Y2 }) |factor|
            try std.testing.expectEqual(@as(u320, scalar) * factor % FR_MOD, mulMod(scalar, factor));
    }
}

test "BN254 multiplication by scalars whose second GLV half is negative" {
    const t = std.testing;
    const hx: u256 = 0x28e4a7df08ed647f6bd1c36eddb3bdd4abd2e5ccdc5f11988ff59fdfde37d31e;
    const hy: u256 = 0x1cf7d5f216b428e9c160c7d32803ce801d642cc41af2268531d606ae4285d0cc;
    const a: u256 = 0x2e5753bb557ae00088950bc1dafbb768eb4cb0ec4b7d51092be9183b2b26016f;
    const b: u256 = 0x0e8c6b2f8fc876a6d97a5ac356b2e8039523cfe71cf19beb93aff8c8b3866355;
    // Expected points come from affine double-and-add in Python.
    const cases = [_]struct { x: u256, y: u256, scalar: u256, want: [2]u256 }{
        .{ .x = 1, .y = 2, .scalar = a, .want = .{ 0x199c292f04095bd8bb772e37804b11962224fe3511627f9f86e9a47cdda6bb73, 0x0f0deec7577b484f4394e4922a27b390fd63b731ea9bea55e826345e99fb95ce } },
        .{ .x = 1, .y = 2, .scalar = b, .want = .{ 0x2bfb97588026856d7e744fcfae35e229b73e4a8ef3549e1a39f1c8606d646045, 0x038d9aaf87f3dee838dc3169258f96e7c0502caf57a09726a65194835721b23c } },
        .{ .x = hx, .y = hy, .scalar = a, .want = .{ 0x18ed15503e014ce513033c84d6f94a8126b088ef7fa9daff1e93cb6eaa9c9e15, 0x0bfcb4c023a0e5529f3aba88201dd18346c95d0e905f0aed0cf4de2de554a665 } },
        .{ .x = hx, .y = hy, .scalar = b, .want = .{ 0x1d20a077e8fcf74ae751c8e1719ecb8748380df04cfb12b6658dbc670908630c, 0x1246f7bb6baa27e4eb5624f3552b44b31bb846ccdc40a5181005e120ee79ffdc } },
        // The same scalar plus the group order, which fits in 256 bits.
        .{ .x = 1, .y = 2, .scalar = a + FR_MOD, .want = .{ 0x199c292f04095bd8bb772e37804b11962224fe3511627f9f86e9a47cdda6bb73, 0x0f0deec7577b484f4394e4922a27b390fd63b731ea9bea55e826345e99fb95ce } },
    };
    for (cases) |case| {
        const input = pointAndScalar(case.x, case.y, case.scalar);
        const result = try executeWithHardfork(t.allocator, &input, 6_000, .OSAKA);
        defer result.deinit(t.allocator);
        try t.expectEqual(@as(u64, 6_000), result.gas_used);
        try t.expectEqual(case.want[0], std.mem.readInt(u256, result.output[0..32], .big));
        try t.expectEqual(case.want[1], std.mem.readInt(u256, result.output[32..64], .big));
    }
}

test "BN254 multiplication keeps the edge cases of the precompile" {
    const t = std.testing;
    const a: u256 = 0x2e5753bb557ae00088950bc1dafbb768eb4cb0ec4b7d51092be9183b2b26016f;
    // Infinity, and a zero or full-order scalar, give infinity.
    for ([_][96]u8{ pointAndScalar(0, 0, a), pointAndScalar(1, 2, 0), pointAndScalar(1, 2, FR_MOD) }) |input| {
        const result = try executeWithHardfork(t.allocator, &input, 6_000, .OSAKA);
        defer result.deinit(t.allocator);
        try t.expectEqualSlices(u8, &@as([64]u8, @splat(0)), result.output);
    }
    // Off the curve, and coordinates outside the field.
    for ([_][96]u8{ pointAndScalar(1, 3, a), pointAndScalar(1, FP_MOD, a), pointAndScalar(1, FP_MOD + 2, a), pointAndScalar(FP_MOD + 1, 2, a), pointAndScalar(1, 0, a) }) |input|
        try t.expectError(error.InvalidPoint, executeWithHardfork(t.allocator, &input, 6_000, .OSAKA));
    const input = pointAndScalar(1, 2, a);
    try t.expectError(error.OutOfGas, executeWithHardfork(t.allocator, &input, 5_999, .OSAKA));
    try t.expectError(error.OutOfGas, executeWithHardfork(t.allocator, &input, 39_999, .BYZANTIUM));
    // Short input is padded with zeros: this scalar is `a` with its last byte cleared.
    const short = try executeWithHardfork(t.allocator, input[0..95], 6_000, .OSAKA);
    defer short.deinit(t.allocator);
    const padded = pointAndScalar(1, 2, a & ~@as(u256, 0xff));
    const full = try executeWithHardfork(t.allocator, &padded, 6_000, .OSAKA);
    defer full.deinit(t.allocator);
    try t.expectEqualSlices(u8, full.output, short.output);
}
