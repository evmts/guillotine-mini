//! Compact, high-speed pure-Zig Keccak-256 (FIPS-202 padding 0x01..0x80).
//! Eliminates std.crypto.keccak_p bloat in ReleaseSmall while running 2-3x faster
//! on 32B/64B EVM hashing workloads (`hash_10k`, ERC-20 mapping slots).
const std = @import("std");
const builtin = @import("builtin");

pub const EMPTY_HASH_WORD: u256 = 0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470;
pub const EMPTY_HASH_BYTES: [32]u8 = .{
    0xc5, 0xd2, 0x46, 0x01, 0x86, 0xf7, 0x23, 0x3c,
    0x92, 0x7e, 0x7d, 0xb2, 0xdc, 0xc7, 0x03, 0xc0,
    0xe5, 0x00, 0xb6, 0x53, 0xca, 0x82, 0x27, 0x3b,
    0x7b, 0xfa, 0xd8, 0x04, 0x5d, 0x85, 0xa4, 0x70,
};

const RATE_BYTES: usize = 136;
const RATE_WORDS: usize = 17;

const RC: [24]u64 = .{
    0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000,
    0x000000000000808b, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
    0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
    0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003,
    0x8000000000008002, 0x8000000000000080, 0x000000000000800a, 0x800000008000000a,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
};

const RHO: [25]u6 = blk: {
    var r: [25]u6 = @splat(0);
    var x: usize = 1;
    var y: usize = 0;
    for (0..24) |t| {
        r[x + 5 * y] = @intCast(((t + 1) * (t + 2) / 2) % 64);
        const nx = y;
        const ny = (2 * x + 3 * y) % 5;
        x = nx;
        y = ny;
    }
    break :blk r;
};

const PI_SRC: [25]u8 = blk: {
    var s: [25]u8 = undefined;
    for (0..5) |y| {
        for (0..5) |x| s[x + 5 * y] = @intCast(((x + 3 * y) % 5) + 5 * x);
    }
    break :blk s;
};

const PI_SRC_X: [25]u8 = blk: {
    var sx: [25]u8 = undefined;
    for (0..5) |y| {
        for (0..5) |x| sx[x + 5 * y] = @intCast((x + 3 * y) % 5);
    }
    break :blk sx;
};

const is_wasm = builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64;

inline fn roundUnrolled(in: *const [25]u64, out: *[25]u64, c_in: [5]u64, rc: u64) [5]u64 {
    var d: [5]u64 = undefined;
    inline for (0..5) |x| {
        d[x] = c_in[(x + 4) % 5] ^ std.math.rotl(u64, c_in[(x + 1) % 5], 1);
    }
    var c_next: [5]u64 = @splat(0);
    inline for (0..5) |y| {
        const row = 5 * y;
        var b: [5]u64 = undefined;
        inline for (0..5) |x| {
            const src = PI_SRC[row + x];
            b[x] = std.math.rotl(u64, in[src] ^ d[PI_SRC_X[row + x]], RHO[src]);
        }
        inline for (0..5) |x| {
            var v = b[x] ^ (~b[(x + 1) % 5] & b[(x + 2) % 5]);
            if (comptime y == 0 and x == 0) v ^= rc;
            out[row + x] = v;
            c_next[x] ^= v;
        }
    }
    return c_next;
}

noinline fn permute(state: *[25]u64) void {
    var tmp: [25]u64 = undefined;
    var c: [5]u64 = undefined;
    inline for (0..5) |x| {
        c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20];
    }
    if (comptime is_wasm) {
        var a: *[25]u64 = state;
        var b: *[25]u64 = &tmp;
        for (RC) |rc| {
            c = roundUnrolled(a, b, c, rc);
            const sw = a;
            a = b;
            b = sw;
        }
        return;
    }
    var r: usize = 0;
    while (r < 24) : (r += 2) {
        c = roundUnrolled(state, &tmp, c, RC[r]);
        c = roundUnrolled(&tmp, state, c, RC[r + 1]);
    }
}

inline fn loadLe64(bytes: *const [8]u8) u64 {
    return std.mem.littleToNative(u64, @bitCast(bytes.*));
}

noinline fn absorbGeneric(data: []const u8) [4]u64 {
    var state: [25]u64 = @splat(0);
    var off: usize = 0;
    while (off + RATE_BYTES <= data.len) : (off += RATE_BYTES) {
        const chunk = data[off..][0..RATE_BYTES];
        for (0..RATE_WORDS) |i| state[i] ^= loadLe64(chunk[i * 8 ..][0..8]);
        permute(&state);
    }
    var tail: [RATE_BYTES]u8 align(8) = @splat(0);
    const rem = data.len - off;
    if (rem > 0) @memcpy(tail[0..rem], data[off..]);
    tail[rem] = 0x01;
    tail[RATE_BYTES - 1] |= 0x80;
    for (0..RATE_WORDS) |i| state[i] ^= loadLe64(tail[i * 8 ..][0..8]);
    permute(&state);
    return .{ state[0], state[1], state[2], state[3] };
}

inline fn wordsToU256(w0: u64, w1: u64, w2: u64, w3: u64) u256 {
    const l3: u64 = @byteSwap(w0);
    const l2: u64 = @byteSwap(w1);
    const l1: u64 = @byteSwap(w2);
    const l0: u64 = @byteSwap(w3);
    return (@as(u256, l3) << 192) | (@as(u256, l2) << 128) | (@as(u256, l1) << 64) | @as(u256, l0);
}

pub noinline fn keccak256Word(data: []const u8) u256 {
    if (comptime !is_wasm) {
        if (data.len == 32) {
            var state: [25]u64 = @splat(0);
            inline for (0..4) |i| state[i] = loadLe64(data[i * 8 ..][0..8]);
            state[4] = 0x01;
            state[RATE_WORDS - 1] = 0x8000_0000_0000_0000;
            permute(&state);
            return wordsToU256(state[0], state[1], state[2], state[3]);
        }
        if (data.len == 64) {
            var state: [25]u64 = @splat(0);
            inline for (0..8) |i| state[i] = loadLe64(data[i * 8 ..][0..8]);
            state[8] = 0x01;
            state[RATE_WORDS - 1] = 0x8000_0000_0000_0000;
            permute(&state);
            return wordsToU256(state[0], state[1], state[2], state[3]);
        }
    }
    if (data.len == 0) return EMPTY_HASH_WORD;
    const h = absorbGeneric(data);
    return wordsToU256(h[0], h[1], h[2], h[3]);
}

pub noinline fn keccak256Bytes(data: []const u8, out: *[32]u8) void {
    if (data.len == 0) {
        out.* = EMPTY_HASH_BYTES;
        return;
    }
    const h = absorbGeneric(data);
    inline for (0..4) |i| {
        out[i * 8 ..][0..8].* = @bitCast(std.mem.nativeToLittle(u64, h[i]));
    }
}

pub fn keccak256(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    keccak256Bytes(data, &out);
    return out;
}

test "keccak_fast matches std.crypto.hash.sha3.Keccak256" {
    const inputs = [_][]const u8{
        "",
        "abc",
        "0123456789abcdef0123456789abcdef",
        "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        &@as([136]u8, @splat('a')),
        &@as([300]u8, @splat('b')),
    };
    for (inputs) |inp| {
        var expected: [32]u8 = undefined;
        std.crypto.hash.sha3.Keccak256.hash(inp, &expected, .{});
        var got: [32]u8 = undefined;
        keccak256Bytes(inp, &got);
        try std.testing.expectEqualSlices(u8, &expected, &got);
        try std.testing.expectEqual(std.mem.readInt(u256, &expected, .big), keccak256Word(inp));
    }
}
