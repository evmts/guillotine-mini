//! High-performance 256-bit and 512-by-256 unsigned arithmetic (intx/ruint style).
//! Replaces LLVM's slow bit-by-bit restoring u256/u512 division with hardware-assisted
//! 64-bit limb Knuth Algorithm D and exact 256x256->512 modular reduction.
const std = @import("std");
const builtin = @import("builtin");

const is_wasm = builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64;

noinline fn readBeWasm(bytes: *const [32]u8) u256 {
    const w3: u256 = std.mem.readInt(u64, bytes[0..8], .big);
    const w2: u256 = std.mem.readInt(u64, bytes[8..16], .big);
    const w1: u256 = std.mem.readInt(u64, bytes[16..24], .big);
    const w0: u256 = std.mem.readInt(u64, bytes[24..32], .big);
    return (w3 << 192) | (w2 << 128) | (w1 << 64) | w0;
}

noinline fn writeBeWasm(out: *[32]u8, value: u256) void {
    std.mem.writeInt(u64, out[0..8], @truncate(value >> 192), .big);
    std.mem.writeInt(u64, out[8..16], @truncate(value >> 128), .big);
    std.mem.writeInt(u64, out[16..24], @truncate(value >> 64), .big);
    std.mem.writeInt(u64, out[24..32], @truncate(value), .big);
}

/// Read a big-endian 256-bit unsigned integer. Shared out-of-line on wasm32 to avoid
/// duplicating ~250 bytes of 32-bit byte-swap logic at every call site; fully inline on native.
pub inline fn readBe(bytes: *const [32]u8) u256 {
    if (comptime is_wasm) return readBeWasm(bytes);
    return std.mem.readInt(u256, bytes, .big);
}

/// Write a big-endian 256-bit unsigned integer. Shared out-of-line on wasm32; fully inline on native.
pub inline fn writeBe(out: *[32]u8, value: u256) void {
    if (comptime is_wasm) {
        writeBeWasm(out, value);
        return;
    }
    std.mem.writeInt(u256, out, value, .big);
}

pub const DivRem = struct {
    q: u256,
    r: u256,
};

/// Hardware-assisted 128-by-64 division. Caller guarantees `hi < d` (and therefore `d != 0`).
inline fn divRem128by64(hi: u64, lo: u64, d: u64) struct { q: u64, r: u64 } {
    if (comptime builtin.cpu.arch == .x86_64) {
        var q: u64 = undefined;
        var r: u64 = undefined;
        asm ("divq %[d]"
            : [q] "={rax}" (q),
              [r] "={rdx}" (r),
            : [lo] "{rax}" (lo),
              [hi] "{rdx}" (hi),
              [d] "rm" (d),
        );
        return .{ .q = q, .r = r };
    }
    const full = (@as(u128, hi) << 64) | lo;
    const q: u64 = @truncate(full / d);
    return .{ .q = q, .r = @truncate(full - @as(u128, q) * d) };
}

inline fn toLimbs(x: u256) [4]u64 {
    return .{
        @truncate(x),
        @truncate(x >> 64),
        @truncate(x >> 128),
        @truncate(x >> 192),
    };
}

inline fn fromLimbs(l: [4]u64) u256 {
    return @as(u256, l[0]) |
        (@as(u256, l[1]) << 64) |
        (@as(u256, l[2]) << 128) |
        (@as(u256, l[3]) << 192);
}

inline fn limbLen(comptime N: usize, a: [N]u64) usize {
    var i: usize = N;
    while (i > 0) {
        i -= 1;
        if (a[i] != 0) return i + 1;
    }
    return 0;
}

/// Shared Knuth Algorithm D over `u_in[0..u_len]` (up to 8 limbs) divided by `v[0..n]` (n = 2..4).
/// Writes quotient limbs to `q_out` when non-null and returns the 4-limb remainder.
noinline fn knuthDivRem(u_in: []const u64, v: [4]u64, n: usize, q_out: ?*[4]u64) [4]u64 {
    const u_len = u_in.len;
    const m = u_len - n;
    const shift: u6 = @intCast(@clz(v[n - 1]));
    var vn: [4]u64 = .{ 0, 0, 0, 0 };
    var un: [9]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0 };

    if (shift > 0) {
        const rshift: u6 = @intCast(@as(u7, 64) - shift);
        var i: usize = n - 1;
        while (i > 0) : (i -= 1) {
            vn[i] = (v[i] << shift) | (v[i - 1] >> rshift);
        }
        vn[0] = v[0] << shift;

        un[u_len] = u_in[u_len - 1] >> rshift;
        i = u_len - 1;
        while (i > 0) : (i -= 1) {
            un[i] = (u_in[i] << shift) | (u_in[i - 1] >> rshift);
        }
        un[0] = u_in[0] << shift;
    } else {
        vn = v;
        for (0..u_len) |i| un[i] = u_in[i];
    }

    const vn1: u128 = vn[n - 1];
    const vn2: u128 = vn[n - 2];

    var j_plus_1: usize = m + 1;
    while (j_plus_1 > 0) {
        j_plus_1 -= 1;
        const j = j_plus_1;

        const dividend: u128 = (@as(u128, un[j + n]) << 64) | un[j + n - 1];
        var qhat: u128 = dividend / vn1;
        var rhat: u128 = dividend - qhat * vn1;

        while (qhat >= (@as(u128, 1) << 64) or qhat * vn2 > ((rhat << 64) | un[j + n - 2])) {
            qhat -= 1;
            rhat += vn1;
            if (rhat >= (@as(u128, 1) << 64)) break;
        }

        var borrow: u128 = 0;
        for (0..n) |i| {
            const p: u128 = qhat * vn[i];
            const sub_lo: u64 = @truncate(p);
            const sub_hi: u64 = @truncate(p >> 64);
            const s1 = @subWithOverflow(un[j + i], sub_lo);
            const s2 = @subWithOverflow(s1[0], @as(u64, @truncate(borrow)));
            un[j + i] = s2[0];
            borrow = @as(u128, sub_hi) + s1[1] + s2[1];
        }
        const final_sub = @subWithOverflow(un[j + n], @as(u64, @truncate(borrow)));
        un[j + n] = final_sub[0];

        if (q_out) |qo| qo[j] = @truncate(qhat);
        if (final_sub[1] != 0) {
            if (q_out) |qo| qo[j] -= 1;
            var carry: u128 = 0;
            for (0..n) |i| {
                const sum = @as(u128, un[j + i]) + vn[i] + carry;
                un[j + i] = @truncate(sum);
                carry = sum >> 64;
            }
            un[j + n] +%= @truncate(carry);
        }
    }

    var r: [4]u64 = .{ 0, 0, 0, 0 };
    if (shift > 0) {
        const lshift: u6 = @intCast(@as(u7, 64) - shift);
        for (0..n - 1) |i| {
            r[i] = (un[i] >> shift) | (un[i + 1] << lshift);
        }
        r[n - 1] = un[n - 1] >> shift;
    } else {
        for (0..n) |i| r[i] = un[i];
    }
    return r;
}

/// Fast 256-bit unsigned division and remainder. Caller ensures b != 0.
pub noinline fn divRem(a: u256, b: u256) DivRem {
    if (a < b) return .{ .q = 0, .r = a };
    if (a == b) return .{ .q = 1, .r = 0 };

    // Fast path: both fit in u64 (1 hardware udiv)
    if ((a >> 64) == 0) {
        const a64: u64 = @truncate(a);
        const b64: u64 = @truncate(b);
        const q = a64 / b64;
        return .{ .q = q, .r = a64 - q * b64 };
    }

    const u = toLimbs(a);
    const v = toLimbs(b);

    // Fast path: single-limb divisor (b < 2^64) using hardware 128-by-64 division
    if ((b >> 64) == 0) {
        const d: u64 = v[0];
        var rem: u64 = 0;
        var q: [4]u64 = .{ 0, 0, 0, 0 };
        var i: usize = 4;
        while (i > 0) {
            i -= 1;
            if (rem == 0 and u[i] < d) {
                rem = u[i];
                continue;
            }
            const dr = divRem128by64(rem, u[i], d);
            q[i] = dr.q;
            rem = dr.r;
        }
        return .{ .q = fromLimbs(q), .r = @as(u256, rem) };
    }

    // Fast path: both fit in u128
    if ((a >> 128) == 0) {
        const a128: u128 = @truncate(a);
        const b128: u128 = @truncate(b);
        const q = a128 / b128;
        return .{ .q = q, .r = a128 - q * b128 };
    }

    const n = limbLen(4, v);
    const u_len = limbLen(4, u);
    var q: [4]u64 = .{ 0, 0, 0, 0 };
    const r = knuthDivRem(u[0..u_len], v, n, &q);
    return .{ .q = fromLimbs(q), .r = fromLimbs(r) };
}

pub inline fn divInline(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    if ((b >> 64) == 0) {
        const b64: u64 = @truncate(b);
        if ((a >> 64) == 0) return @as(u64, @truncate(a)) / b64;
        if ((a >> 128) == 0) {
            const hi: u64 = @truncate(a >> 64);
            if (hi < b64) return divRem128by64(hi, @truncate(a), b64).q;
        }
    }
    return divRem(a, b).q;
}

pub inline fn modInline(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    if ((b >> 64) == 0) {
        const b64: u64 = @truncate(b);
        if ((a >> 64) == 0) return @as(u64, @truncate(a)) % b64;
        if ((a >> 128) == 0) {
            const hi: u64 = @truncate(a >> 64);
            if (hi < b64) return divRem128by64(hi, @truncate(a), b64).r;
        }
    }
    return divRem(a, b).r;
}

pub inline fn sdivInline(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    const a_neg = (a >> 255) != 0;
    const b_neg = (b >> 255) != 0;
    const abs_a = if (a_neg) (0 -% a) else a;
    const abs_b = if (b_neg) (0 -% b) else b;
    if ((abs_b >> 64) == 0) {
        const b64: u64 = @truncate(abs_b);
        if ((abs_a >> 64) == 0) {
            const q: u256 = @as(u64, @truncate(abs_a)) / b64;
            return if (a_neg != b_neg) (0 -% q) else q;
        }
        if ((abs_a >> 128) == 0) {
            const hi: u64 = @truncate(abs_a >> 64);
            if (hi < b64) {
                const q: u256 = divRem128by64(hi, @truncate(abs_a), b64).q;
                return if (a_neg != b_neg) (0 -% q) else q;
            }
        }
    }
    return sdiv(a, b);
}

pub noinline fn div(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    return divRem(a, b).q;
}

pub noinline fn mod(a: u256, b: u256) u256 {
    if (b == 0) return 0;
    return divRem(a, b).r;
}

noinline fn signedDivRem(a: u256, b: u256, want_rem: bool) u256 {
    if (b == 0) return 0;
    const min_signed = @as(u256, 1) << 255;
    if (a == min_signed and b == std.math.maxInt(u256)) return if (want_rem) 0 else min_signed;
    const a_neg = (a >> 255) != 0;
    const b_neg = (b >> 255) != 0;
    const abs_a = if (a_neg) (0 -% a) else a;
    const abs_b = if (b_neg) (0 -% b) else b;
    const dr = divRem(abs_a, abs_b);
    if (want_rem) return if (a_neg) (0 -% dr.r) else dr.r;
    return if (a_neg != b_neg) (0 -% dr.q) else dr.q;
}

/// Signed 256-bit division (EVM SDIV semantics: /0 => 0, MIN/-1 => MIN).
pub inline fn sdiv(a: u256, b: u256) u256 {
    return signedDivRem(a, b, false);
}

/// Signed 256-bit remainder (EVM SMOD semantics: %0 => 0, MIN%-1 => 0).
pub inline fn smod(a: u256, b: u256) u256 {
    return signedDivRem(a, b, true);
}

/// EVM SIGNEXTEND(byte_num, val).
pub noinline fn signextend(byte_num: u256, val: u256) u256 {
    if (byte_num >= 31) return val;
    const bit_idx: u8 = @intCast(byte_num * 8 + 7);
    const mask = (@as(u256, 1) << bit_idx) - 1;
    return if (((val >> bit_idx) & 1) != 0) (val | ~mask) else (val & mask);
}

/// EVM wrapping 256-bit exponentiation `base ** exponent`.
pub noinline fn exp(base: u256, exponent: u256) u256 {
    var result: u256 = 1;
    var b = base;
    var e = exponent;
    while (e > 0) : (e >>= 1) {
        if ((e & 1) != 0) result *%= b;
        b *%= b;
    }
    return result;
}

/// Fast overflow-free (a + b) % m. Returns 0 when m == 0.
pub noinline fn addmod(a: u256, b: u256, m: u256) u256 {
    if (m == 0) return 0;
    const am = if (a >= m) divRem(a, m).r else a;
    const bm = if (b >= m) divRem(b, m).r else b;
    const space = m - am;
    return if (bm >= space) bm - space else am + bm;
}

/// Exact 256x256 -> 512-bit product in 8 little-endian u64 limbs.
fn mulFull256(a_in: u256, b_in: u256) [8]u64 {
    const a = toLimbs(a_in);
    const b = toLimbs(b_in);
    var p: [8]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };
    for (0..4) |i| {
        if (a[i] != 0) {
            var carry: u128 = 0;
            const ai: u128 = a[i];
            for (0..4) |j| {
                const prod = ai * @as(u128, b[j]) + p[i + j] + carry;
                p[i + j] = @truncate(prod);
                carry = prod >> 64;
            }
            p[i + 4] = @truncate(carry);
        }
    }
    return p;
}

/// Fast (a * b) % m for full 256-bit operands without invoking u512 restoring division.
pub fn mulmod(a: u256, b: u256, m: u256) u256 {
    if (m == 0 or a == 0 or b == 0) return 0;

    // Fast path: product fits in u128 and m fits in u128
    if ((a >> 64) == 0 and (b >> 64) == 0) {
        const prod: u128 = @as(u128, @truncate(a)) * @as(u128, @truncate(b));
        if ((m >> 128) != 0) return @as(u256, prod);
        return @as(u256, prod % @as(u128, @truncate(m)));
    }

    const prod = mulFull256(a, b);
    const u_len = limbLen(8, prod);
    if (u_len == 0) return 0;

    const v = toLimbs(m);
    const n = limbLen(4, v);

    // If product fits in 256 bits, use fast 256-bit divRem
    if (u_len <= 4) {
        const p256 = fromLimbs(.{ prod[0], prod[1], prod[2], prod[3] });
        return divRem(p256, m).r;
    }

    // Fast path: 1-limb modulus
    if (n == 1) {
        const d: u128 = v[0];
        var rem: u128 = 0;
        var i: usize = u_len;
        while (i > 0) {
            i -= 1;
            rem = ((rem << 64) | prod[i]) % d;
        }
        return @as(u256, rem);
    }

    return fromLimbs(knuthDivRem(prod[0..u_len], v, n, null));
}

test "u256_math matches native Zig division, mod, addmod, mulmod across edge cases and PRNG" {
    const testing = std.testing;
    const max_u256 = std.math.maxInt(u256);

    const edge_vals = [_]u256{
        0,
        1,
        2,
        7,
        (@as(u256, 1) << 64) - 1,
        @as(u256, 1) << 64,
        (@as(u256, 1) << 64) + 1,
        (@as(u256, 1) << 128) - 1,
        @as(u256, 1) << 128,
        (@as(u256, 1) << 192) - 1,
        @as(u256, 1) << 192,
        (@as(u256, 1) << 255),
        max_u256 - 1,
        max_u256,
        // Knuth Algorithm D add-back torture vectors (divisor MSB=1, next limb=max, dividend close)
        0x8000000000000000_ffffffffffffffff_0000000000000000_0000000000000001,
        0x7fffffffffffffff_ffffffffffffffff_ffffffffffffffff_ffffffffffffffff,
        0x8000000000000000_0000000000000000_0000000000000000_0000000000000001,
    };

    for (edge_vals) |a| {
        for (edge_vals) |b| {
            const expected_div = if (b == 0) 0 else a / b;
            const expected_mod = if (b == 0) 0 else a % b;
            try testing.expectEqual(expected_div, div(a, b));
            try testing.expectEqual(expected_div, divInline(a, b));
            try testing.expectEqual(expected_mod, mod(a, b));
            try testing.expectEqual(expected_mod, modInline(a, b));
            try testing.expectEqual(sdiv(a, b), sdivInline(a, b));
        }
    }

    var prng = std.Random.DefaultPrng.init(0xdeadbeef_cafebabe);
    const rand = prng.random();
    for (0..5000) |_| {
        const a = rand.int(u256);
        const b_shift: u8 = @intCast(rand.uintLessThan(u16, 256));
        const b = rand.int(u256) >> b_shift;
        const m_shift: u8 = @intCast(rand.uintLessThan(u16, 256));
        const m = rand.int(u256) >> m_shift;

        const exp_div = if (b == 0) 0 else a / b;
        const exp_mod = if (b == 0) 0 else a % b;
        try testing.expectEqual(exp_div, div(a, b));
        try testing.expectEqual(exp_div, divInline(a, b));
        try testing.expectEqual(exp_mod, mod(a, b));
        try testing.expectEqual(exp_mod, modInline(a, b));
        try testing.expectEqual(sdiv(a, b), sdivInline(a, b));

        const exp_addmod: u256 = if (m == 0) 0 else @truncate((@as(u512, a) + @as(u512, b)) % @as(u512, m));
        try testing.expectEqual(exp_addmod, addmod(a, b, m));

        const exp_mulmod: u256 = if (m == 0) 0 else @truncate((@as(u512, a) * @as(u512, b)) % @as(u512, m));
        try testing.expectEqual(exp_mulmod, mulmod(a, b, m));
    }
}
