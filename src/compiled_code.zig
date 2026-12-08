//! Basic-block gas/stack fusion & superinstruction bytecode compiler for guillotine-mini.
//!
//! Compiles raw EVM bytecode into a compact 8-byte instruction stream (`Inst`) in a single
//! linear pass:
//! - Basic-block static gas & stack-bounds fusion (`begin_block`): validates total block gas,
//!   minimum stack depth, and peak stack growth once per basic block instead of per opcode.
//! - Pre-decoded immediates (`push_u32` for 32-bit values, `const_pool` for wider constants).
//! - Pre-validated zero-branch static jump targets (`push_jump`, `push_jumpi`,
//!   `iszero_push_jumpi`, `dup1_iszero_push_jumpi`; invalid targets lower to `.bad_jump`).
//! - Immediate arithmetic/comparison/bitwise superinstructions (`push_add`, `push_sub`,
//!   `push_swap1_sub`, `push_mul`, `push_lt`, `push_swap1_lt`, `push_gt`, `push_swap1_gt`,
//!   `push_eq`, `push_and`, `push_and_addr`, `push_shl`, `push_shr`, `swap1_pop`).
//! - Inlined memory, calldata, keccak256, and storage (`sload`, `sstore`) opcodes.
//! - Trailing sentinel `.stop` so the dispatch loop never checks `ip >= ops.len`.
//!
//! Safety guarantee: whenever a `begin_block` entry check fails (OutOfGas / StackUnderflow /
//! StackOverflow), execution falls back to the exact un-fused opcode interpreter from the
//! block's original `raw_pc`, preserving exact EVM error semantics and error PCs.

const std = @import("std");
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const Hardfork = primitives.Hardfork;
const hardfork_hooks = @import("hardfork_hooks.zig");
const u256_math = @import("u256_math.zig");

pub const INVALID_TARGET: u32 = std.math.maxInt(u32);

/// Bytecode size threshold below which contracts compile immediately on first call.
/// Larger contracts run zero-compile Tier-0 on their first cold call and compile on
/// their second call (or via OSR on a hot backward loop).
pub const EAGER_COMPILE_MAX_BYTES: usize = 512;

pub const HardforkFlags = packed struct(u8) {
    has_push0: bool = false,
    has_shift: bool = false,
    has_mcopy: bool = false,
    has_returndata: bool = false,
    is_amsterdam: bool = false,
    _pad: u3 = 0,

    pub fn fromHardfork(hf: Hardfork) HardforkFlags {
        return .{
            .has_push0 = hf.isAtLeast(.SHANGHAI),
            .has_shift = hf.isAtLeast(.CONSTANTINOPLE),
            .has_mcopy = hf.isAtLeast(.CANCUN),
            .has_returndata = hf.isAtLeast(.BYZANTIUM),
            .is_amsterdam = hardfork_hooks.supportsAmsterdam(hf),
        };
    }

    pub inline fn asU8(self: HardforkFlags) u8 {
        return @bitCast(self);
    }
};

pub const BlockMeta = packed struct(u24) {
    gas: u12,
    min_stack: u6,
    max_growth: u6,
};

pub const Op = enum(u8) {
    begin_block,
    // Fused superinstructions
    push_u32,
    push_const,
    push_push,
    push_dup,
    push_jump,
    push_jumpi,
    iszero_push_jumpi,
    dup_iszero_push_jumpi,
    lt_push_jumpi,
    lt_iszero_push_jumpi,
    gt_iszero_push_jumpi,
    eq_push_jumpi,
    eq_iszero_push_jumpi,
    bad_jump,
    push_add,
    push_sub,
    push_swap1_sub,
    push_mul,
    push_lt,
    push_swap1_lt,
    push_gt,
    push_swap1_gt,
    push_eq,
    push_and,
    push_and_addr,
    push_shl,
    push_shr,
    dup_add,
    swap1_pop,
    swap2_pop,
    swap1_swap2,
    swap2_swap1,
    pop_pop,
    // In-block memory ops (static 3 gas prepaid in `begin_block`; `b` = remaining block gas for cold expansion)
    mload,
    mstore,
    mstore8,
    add_mload,
    add_mstore,
    push_mload,
    push_mstore,
    dup2_mstore,
    // Pure static-gas opcodes (executed with zero per-op gas/stack checks inside a block)
    stop,
    add,
    mul,
    sub,
    div,
    sdiv,
    mod,
    smod,
    addmod,
    mulmod,
    signextend,
    lt,
    gt,
    slt,
    sgt,
    eq,
    iszero,
    bit_and,
    bit_or,
    bit_xor,
    bit_not,
    byte_op,
    shl,
    shr,
    sar,
    address_op,
    caller,
    callvalue,
    calldatasize,
    returndatasize,
    pop,
    push0,
    dup1,
    dup2,
    dup3,
    dup4,
    dup5,
    dup6,
    dup7,
    dup8,
    dup,
    swap1,
    swap2,
    swap3,
    swap4,
    swap5,
    swap6,
    swap,
    jump,
    jumpi,
    pc_op,
    msize,
    calldataload,
    // Out-of-block dynamic opcodes (close static block first)
    mcopy,
    keccak256,
    sload,
    sstore,
    // Fallback to standard Dispatcher.execute() at raw_pc (`data`)
    fallback,
};

/// Compact 8-byte compiled instruction (halves L1 cache footprint vs 16-byte layout).
pub const Inst = extern struct {
    op: Op,
    a: u8 = 0,
    b: u16 = 0,
    data: u32 = 0,

    pub inline fn blockMeta(self: Inst) BlockMeta {
        const bits: u24 = @as(u24, self.a) | (@as(u24, self.b) << 8);
        return @bitCast(bits);
    }

    pub inline fn setBlockMeta(self: *Inst, meta: BlockMeta) void {
        const bits: u24 = @bitCast(meta);
        self.a = @truncate(bits);
        self.b = @truncate(bits >> 8);
    }
};

comptime {
    if (@sizeOf(Inst) != 8) @compileError("compiled_code.Inst must stay 8 bytes");
}

pub const JumpDestEntry = struct {
    pc: u32,
    ip: u32,
};

/// O(log J) lookup of valid JUMPDEST `pc` -> compiled instruction index `ip`.
pub inline fn resolveJumpDestSlice(jumpdests: []const JumpDestEntry, target_pc: u32) ?u32 {
    var lo: usize = 0;
    var hi: usize = jumpdests.len;
    while (lo < hi) {
        const mid = lo + ((hi - lo) >> 1);
        const mid_pc = jumpdests[mid].pc;
        if (mid_pc == target_pc) return jumpdests[mid].ip;
        if (mid_pc < target_pc) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub const CompiledCode = struct {
    ops: []Inst,
    const_pool: []u256,
    jumpdests: []JumpDestEntry,
    /// Exact copy of raw code bytes for collision-free cache lookup (only owned if cached).
    code_copy: []u8 = &.{},
    hash: u64 = 0,
    flags: u8 = 0,

    pub fn deinit(self: *CompiledCode, allocator: std.mem.Allocator) void {
        if (self.ops.len > 0) allocator.free(self.ops);
        if (self.const_pool.len > 0) allocator.free(self.const_pool);
        if (self.jumpdests.len > 0) allocator.free(self.jumpdests);
        if (self.code_copy.len > 0) allocator.free(self.code_copy);
        self.* = .{ .ops = &.{}, .const_pool = &.{}, .jumpdests = &.{} };
    }

    /// O(log J) lookup of valid JUMPDEST `pc` -> compiled instruction index `ip`.
    pub inline fn resolveJumpDest(self: *const CompiledCode, target_pc: u32) ?u32 {
        return resolveJumpDestSlice(self.jumpdests, target_pc);
    }
};

const StaticOpInfo = struct {
    op: Op,
    arg: u8 = 0,
    gas: u32,
    inputs: i32,
    outputs: i32,
};

fn classifyStaticOp(byte: u8, flags: HardforkFlags) ?StaticOpInfo {
    return switch (byte) {
        0x01 => .{ .op = .add, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x02 => .{ .op = .mul, .gas = GasConstants.GasFastStep, .inputs = 2, .outputs = 1 },
        0x03 => .{ .op = .sub, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x04 => .{ .op = .div, .gas = GasConstants.GasFastStep, .inputs = 2, .outputs = 1 },
        0x05 => .{ .op = .sdiv, .gas = GasConstants.GasFastStep, .inputs = 2, .outputs = 1 },
        0x06 => .{ .op = .mod, .gas = GasConstants.GasFastStep, .inputs = 2, .outputs = 1 },
        0x07 => .{ .op = .smod, .gas = GasConstants.GasFastStep, .inputs = 2, .outputs = 1 },
        0x08 => .{ .op = .addmod, .gas = GasConstants.GasMidStep, .inputs = 3, .outputs = 1 },
        0x09 => .{ .op = .mulmod, .gas = GasConstants.GasMidStep, .inputs = 3, .outputs = 1 },
        0x0b => .{ .op = .signextend, .gas = GasConstants.GasFastStep, .inputs = 2, .outputs = 1 },
        0x10 => .{ .op = .lt, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x11 => .{ .op = .gt, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x12 => .{ .op = .slt, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x13 => .{ .op = .sgt, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x14 => .{ .op = .eq, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x15 => .{ .op = .iszero, .gas = GasConstants.GasFastestStep, .inputs = 1, .outputs = 1 },
        0x16 => .{ .op = .bit_and, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x17 => .{ .op = .bit_or, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x18 => .{ .op = .bit_xor, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x19 => .{ .op = .bit_not, .gas = GasConstants.GasFastestStep, .inputs = 1, .outputs = 1 },
        0x1a => .{ .op = .byte_op, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 },
        0x1b => if (flags.has_shift) .{ .op = .shl, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 } else null,
        0x1c => if (flags.has_shift) .{ .op = .shr, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 } else null,
        0x1d => if (flags.has_shift) .{ .op = .sar, .gas = GasConstants.GasFastestStep, .inputs = 2, .outputs = 1 } else null,
        0x30 => .{ .op = .address_op, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 },
        0x33 => .{ .op = .caller, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 },
        0x34 => .{ .op = .callvalue, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 },
        0x35 => .{ .op = .calldataload, .gas = GasConstants.GasFastestStep, .inputs = 1, .outputs = 1 },
        0x36 => .{ .op = .calldatasize, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 },
        0x3d => if (flags.has_returndata) .{ .op = .returndatasize, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 } else null,
        0x50 => .{ .op = .pop, .gas = GasConstants.GasQuickStep, .inputs = 1, .outputs = 0 },
        0x58 => .{ .op = .pc_op, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 },
        0x59 => .{ .op = .msize, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 },
        0x5f => if (flags.has_push0) .{ .op = .push0, .gas = GasConstants.GasQuickStep, .inputs = 0, .outputs = 1 } else null,
        0x80...0x8f => |op| .{
            .op = switch (op) {
                0x80 => .dup1,
                0x81 => .dup2,
                0x82 => .dup3,
                0x83 => .dup4,
                0x84 => .dup5,
                0x85 => .dup6,
                0x86 => .dup7,
                0x87 => .dup8,
                else => .dup,
            },
            .arg = op - 0x7f,
            .gas = GasConstants.GasFastestStep,
            .inputs = @as(i32, op - 0x7f),
            .outputs = @as(i32, op - 0x7f) + 1,
        },
        0x90...0x9f => |op| .{
            .op = switch (op) {
                0x90 => .swap1,
                0x91 => .swap2,
                0x92 => .swap3,
                0x93 => .swap4,
                0x94 => .swap5,
                0x95 => .swap6,
                else => .swap,
            },
            .arg = op - 0x8f,
            .gas = GasConstants.GasFastestStep,
            .inputs = @as(i32, op - 0x8f) + 1,
            .outputs = @as(i32, op - 0x8f) + 1,
        },
        else => null,
    };
}

inline fn readPushU32(code: []const u8, pc: usize, n: usize) u32 {
    var val: u32 = 0;
    const start = pc + 1;
    for (0..n) |i| {
        const b: u8 = if (start + i < code.len) code[start + i] else 0;
        val = (val << 8) | b;
    }
    return val;
}

inline fn readPushU256(code: []const u8, pc: usize, n: usize) u256 {
    var buf: [32]u8 = @as([32]u8, @splat(0));
    const start = pc + 1;
    const avail = if (start < code.len) @min(code.len - start, n) else 0;
    if (avail > 0) {
        @memcpy(buf[32 - n .. 32 - n + avail], code[start .. start + avail]);
    }
    return u256_math.readBe(&buf);
}

const BlockAcc = struct {
    open: bool = false,
    header_ip: usize = 0,
    gas: u32 = 0,
    cur_delta: i32 = 0,
    min_stack: i32 = 0,
    max_growth: i32 = 0,
    mem_ips: [64]usize = undefined,
    mem_count: usize = 0,

    fn openBlock(self: *BlockAcc, ops: *std.ArrayList(Inst), alloc: std.mem.Allocator, raw_pc: usize) !void {
        self.header_ip = ops.items.len;
        try ops.append(alloc, .{ .op = .begin_block, .data = @intCast(raw_pc) });
        self.open = true;
        self.gas = 0;
        self.cur_delta = 0;
        self.min_stack = 0;
        self.max_growth = 0;
        self.mem_count = 0;
    }

    /// Reserve static gas and stack bounds for an instruction (or fused sequence),
    /// transparently splitting the basic block if 24-bit `BlockMeta` limits would overflow.
    fn reserve(
        self: *BlockAcc,
        ops: *std.ArrayList(Inst),
        alloc: std.mem.Allocator,
        raw_pc: usize,
        add_gas: u32,
        min_in: i32,
        peak_grow: i32,
        net_delta: i32,
    ) !void {
        if (self.open) {
            const ng = self.gas + add_gas;
            const nm = @max(self.min_stack, min_in - self.cur_delta);
            const np = @max(self.max_growth, self.cur_delta + peak_grow);
            if (ng > std.math.maxInt(u12) or nm > std.math.maxInt(u6) or np > std.math.maxInt(u6)) {
                self.close(ops);
            }
        }
        if (!self.open) try self.openBlock(ops, alloc, raw_pc);
        self.gas += add_gas;
        const need = min_in - self.cur_delta;
        if (need > self.min_stack) self.min_stack = need;
        const peak = self.cur_delta + peak_grow;
        if (peak > self.max_growth) self.max_growth = peak;
        self.cur_delta += net_delta;
    }

    /// Reserve and append an in-block memory instruction whose `b` field will be
    /// patched to the remaining static gas of the block when `close` runs.
    fn emitMem(
        self: *BlockAcc,
        ops: *std.ArrayList(Inst),
        alloc: std.mem.Allocator,
        raw_pc: usize,
        add_gas: u32,
        min_in: i32,
        peak_grow: i32,
        net_delta: i32,
        op: Op,
        a: u8,
        mem_raw_pc: usize,
    ) !void {
        if (self.open and self.mem_count >= self.mem_ips.len) self.close(ops);
        try self.reserve(ops, alloc, raw_pc, add_gas, min_in, peak_grow, net_delta);
        const ip = ops.items.len;
        self.mem_ips[self.mem_count] = ip;
        self.mem_count += 1;
        try ops.append(alloc, .{
            .op = op,
            .a = a,
            .b = @intCast(self.gas),
            .data = @intCast(mem_raw_pc),
        });
    }

    fn close(self: *BlockAcc, ops: *std.ArrayList(Inst)) void {
        if (!self.open) return;
        for (self.mem_ips[0..self.mem_count]) |mip| {
            ops.items[mip].b = @intCast(self.gas - ops.items[mip].b);
        }
        self.mem_count = 0;
        ops.items[self.header_ip].setBlockMeta(.{
            .gas = @intCast(self.gas),
            .min_stack = @intCast(@max(self.min_stack, 0)),
            .max_growth = @intCast(@max(self.max_growth, 0)),
        });
        self.open = false;
    }
};

const PendingJump = struct {
    inst_ip: usize,
    target_pc: u32,
};

const ADDRESS_MASK_U256: u256 = (@as(u256, 1) << 160) - 1;

pub fn compile(allocator: std.mem.Allocator, code: []const u8, hardfork: Hardfork) !CompiledCode {
    const flags = HardforkFlags.fromHardfork(hardfork);

    var ops: std.ArrayList(Inst) = .empty;
    errdefer ops.deinit(allocator);
    try ops.ensureTotalCapacity(allocator, code.len + 16);

    var const_pool: std.ArrayList(u256) = .empty;
    errdefer const_pool.deinit(allocator);

    var jumpdests: std.ArrayList(JumpDestEntry) = .empty;
    errdefer jumpdests.deinit(allocator);

    var pending_jumps: std.ArrayList(PendingJump) = .empty;
    defer pending_jumps.deinit(allocator);

    var blk = BlockAcc{};
    var pc: usize = 0;

    while (pc < code.len) {
        const b = code[pc];

        // JUMPDEST (0x5b): terminates previous block and starts a new block at this ip.
        if (b == 0x5b) {
            blk.close(&ops);
            const jd_ip: u32 = @intCast(ops.items.len);
            try jumpdests.append(allocator, .{ .pc = @intCast(pc), .ip = jd_ip });
            try blk.reserve(&ops, allocator, pc, GasConstants.JumpdestGas, 0, 0, 0);
            pc += 1;
            continue;
        }

        // STOP (0x00)
        if (b == 0x00) {
            blk.close(&ops);
            try ops.append(allocator, .{ .op = .stop, .data = @intCast(pc) });
            pc += 1;
            continue;
        }

        // DUP1..16 superinstructions: `DUPn + ISZERO + PUSH1..4 + JUMPI`, `DUP2 + MSTORE`, `DUPn + ADD`
        if (b >= 0x80 and b <= 0x8f and pc + 1 < code.len) {
            const dup_n: u8 = b - 0x7f;
            const next_b = code[pc + 1];
            if (next_b == 0x15 and pc + 2 < code.len) {
                const b2 = code[pc + 2];
                if (b2 >= 0x60 and b2 <= 0x63) {
                    const n: usize = @as(usize, b2 - 0x60) + 1;
                    const next_pc = pc + 3 + n;
                    if (next_pc < code.len and code[next_pc] == 0x57) {
                        const target_pc = readPushU32(code, pc + 2, n);
                        try blk.reserve(&ops, allocator, pc, 19, dup_n, 2, 0);
                        const ip = ops.items.len;
                        try ops.append(allocator, .{ .op = .dup_iszero_push_jumpi, .a = dup_n, .data = @intCast(next_pc) });
                        try pending_jumps.append(allocator, .{ .inst_ip = ip, .target_pc = target_pc });
                        blk.close(&ops);
                        pc = next_pc + 1;
                        continue;
                    }
                }
            }
            if (dup_n == 2 and next_b == 0x52) {
                try blk.emitMem(&ops, allocator, pc, 6, 2, 1, -1, .dup2_mstore, 0, pc + 1);
                pc += 2;
                continue;
            }
            if (next_b == 0x01) {
                try blk.reserve(&ops, allocator, pc, 6, dup_n, 1, 0);
                try ops.append(allocator, .{ .op = .dup_add, .a = dup_n });
                pc += 2;
                continue;
            }
        }

        // LT/GT/EQ + [ISZERO] + PUSH1..4 + JUMPI fusion (universal loop/require guard)
        if ((b == 0x10 or b == 0x11 or b == 0x14) and pc + 2 < code.len) {
            const b1 = code[pc + 1];
            if (b1 == 0x15 and pc + 3 < code.len) {
                const b2 = code[pc + 2];
                if (b2 >= 0x60 and b2 <= 0x63) {
                    const n: usize = @as(usize, b2 - 0x60) + 1;
                    const next_pc = pc + 3 + n;
                    if (next_pc < code.len and code[next_pc] == 0x57) {
                        const target_pc = readPushU32(code, pc + 2, n);
                        const fop: Op = switch (b) {
                            0x10 => .lt_iszero_push_jumpi,
                            0x11 => .gt_iszero_push_jumpi,
                            else => .eq_iszero_push_jumpi,
                        };
                        try blk.reserve(&ops, allocator, pc, 19, 2, 0, -2);
                        const ip = ops.items.len;
                        try ops.append(allocator, .{ .op = fop, .data = @intCast(next_pc) });
                        try pending_jumps.append(allocator, .{ .inst_ip = ip, .target_pc = target_pc });
                        blk.close(&ops);
                        pc = next_pc + 1;
                        continue;
                    }
                }
            } else if ((b == 0x10 or b == 0x14) and b1 >= 0x60 and b1 <= 0x63) {
                const n: usize = @as(usize, b1 - 0x60) + 1;
                const next_pc = pc + 2 + n;
                if (next_pc < code.len and code[next_pc] == 0x57) {
                    const target_pc = readPushU32(code, pc + 1, n);
                    const fop: Op = if (b == 0x10) .lt_push_jumpi else .eq_push_jumpi;
                    try blk.reserve(&ops, allocator, pc, 16, 2, 0, -2);
                    const ip = ops.items.len;
                    try ops.append(allocator, .{ .op = fop, .data = @intCast(next_pc) });
                    try pending_jumps.append(allocator, .{ .inst_ip = ip, .target_pc = target_pc });
                    blk.close(&ops);
                    pc = next_pc + 1;
                    continue;
                }
            }
        }

        // ISZERO + PUSH1..4 + JUMPI fusion (Solidity if/require/loop pattern)
        if (b == 0x15 and pc + 1 < code.len) {
            const b1 = code[pc + 1];
            if (b1 >= 0x60 and b1 <= 0x63) {
                const n: usize = @as(usize, b1 - 0x60) + 1;
                const next_pc = pc + 2 + n;
                if (next_pc < code.len and code[next_pc] == 0x57) {
                    const target_pc = readPushU32(code, pc + 1, n);
                    try blk.reserve(&ops, allocator, pc, 16, 1, 1, -1);
                    const ip = ops.items.len;
                    try ops.append(allocator, .{ .op = .iszero_push_jumpi, .data = @intCast(next_pc) });
                    try pending_jumps.append(allocator, .{ .inst_ip = ip, .target_pc = target_pc });
                    blk.close(&ops);
                    pc = next_pc + 1;
                    continue;
                }
            }
        }

        // ADD + MLOAD / ADD + MSTORE fusion (struct/array field indexing)
        if (b == 0x01 and pc + 1 < code.len) {
            const next_b = code[pc + 1];
            if (next_b == 0x51) {
                try blk.emitMem(&ops, allocator, pc, 6, 2, 0, -1, .add_mload, 0, pc + 1);
                pc += 2;
                continue;
            }
            if (next_b == 0x52) {
                try blk.emitMem(&ops, allocator, pc, 6, 3, 0, -3, .add_mstore, 0, pc + 1);
                pc += 2;
                continue;
            }
        }

        // PUSH1..PUSH4 (0x60..0x63) with superinstruction fusion
        if (b >= 0x60 and b <= 0x63) {
            const n: usize = @as(usize, b - 0x60) + 1;
            const imm = readPushU32(code, pc, n);
            const next_pc = pc + 1 + n;

            if (next_pc < code.len) {
                const next_op = code[next_pc];

                // PUSH1..4 + JUMP / JUMPI
                if (next_op == 0x56 or next_op == 0x57) {
                    const is_jump = next_op == 0x56;
                    try blk.reserve(
                        &ops,
                        allocator,
                        pc,
                        if (is_jump) 11 else 13,
                        if (is_jump) 0 else 1,
                        1,
                        if (is_jump) 0 else -1,
                    );
                    const ip = ops.items.len;
                    try ops.append(allocator, .{
                        .op = if (is_jump) .push_jump else .push_jumpi,
                        .data = @intCast(next_pc),
                    });
                    try pending_jumps.append(allocator, .{ .inst_ip = ip, .target_pc = imm });
                    blk.close(&ops);
                    pc = next_pc + 1;
                    continue;
                }

                // PUSH1..4 + SWAP1 + SUB/LT/GT (universal loop decrement `x - imm`, `x < imm`, `x > imm`)
                if (next_op == 0x90 and next_pc + 1 < code.len) {
                    const fused_swap_op: ?Op = switch (code[next_pc + 1]) {
                        0x03 => .push_swap1_sub,
                        0x10 => .push_swap1_lt,
                        0x11 => .push_swap1_gt,
                        else => null,
                    };
                    if (fused_swap_op) |fop| {
                        try blk.reserve(&ops, allocator, pc, 9, 1, 1, 0);
                        try ops.append(allocator, .{ .op = fop, .data = imm });
                        pc = next_pc + 2;
                        continue;
                    }
                }

                // PUSH1..4 + binary ALU op
                const fused_op: ?struct { op: Op, gas: u32 } = switch (next_op) {
                    0x01 => .{ .op = .push_add, .gas = GasConstants.GasFastestStep },
                    0x02 => .{ .op = .push_mul, .gas = GasConstants.GasFastStep },
                    0x03 => .{ .op = .push_sub, .gas = GasConstants.GasFastestStep },
                    0x10 => .{ .op = .push_lt, .gas = GasConstants.GasFastestStep },
                    0x11 => .{ .op = .push_gt, .gas = GasConstants.GasFastestStep },
                    0x14 => .{ .op = .push_eq, .gas = GasConstants.GasFastestStep },
                    0x16 => .{ .op = .push_and, .gas = GasConstants.GasFastestStep },
                    0x1b => if (flags.has_shift) .{ .op = .push_shl, .gas = GasConstants.GasFastestStep } else null,
                    0x1c => if (flags.has_shift) .{ .op = .push_shr, .gas = GasConstants.GasFastestStep } else null,
                    else => null,
                };
                if (fused_op) |f| {
                    try blk.reserve(&ops, allocator, pc, @as(u32, GasConstants.GasFastestStep) + f.gas, 1, 1, 0);
                    try ops.append(allocator, .{ .op = f.op, .data = imm });
                    pc = next_pc + 1;
                    continue;
                }

                // PUSH(<=255) + MLOAD / MSTORE (e.g. `PUSH1 0x40; MLOAD` free-memory pointer)
                if (imm <= 255 and (next_op == 0x51 or next_op == 0x52)) {
                    if (next_op == 0x51) {
                        try blk.emitMem(&ops, allocator, pc, 6, 0, 1, 1, .push_mload, @intCast(imm), next_pc);
                    } else {
                        try blk.emitMem(&ops, allocator, pc, 6, 1, 1, -1, .push_mstore, @intCast(imm), next_pc);
                    }
                    pc = next_pc + 1;
                    continue;
                }

                // PUSH1..4 + DUP1..16 (skip if DUP starts `DUP + ISZERO + PUSH + JUMPI`)
                if (next_op >= 0x80 and next_op <= 0x8f and (next_pc + 1 >= code.len or code[next_pc + 1] != 0x15)) {
                    const dup_n: u8 = next_op - 0x7f;
                    try blk.reserve(&ops, allocator, pc, 6, @as(i32, dup_n) - 1, 2, 2);
                    try ops.append(allocator, .{ .op = .push_dup, .a = dup_n, .data = imm });
                    pc = next_pc + 1;
                    continue;
                }

                // PUSH(<=65535) + PUSH1..4 (preserve downstream `PUSH + JUMP/JUMPI` and `PUSH + SWAP1`)
                if (imm <= std.math.maxInt(u16) and next_op >= 0x60 and next_op <= 0x63) {
                    const n2: usize = @as(usize, next_op - 0x60) + 1;
                    const after_p2 = next_pc + 1 + n2;
                    const steals_better = after_p2 < code.len and
                        (code[after_p2] == 0x56 or code[after_p2] == 0x57 or code[after_p2] == 0x90);
                    if (!steals_better) {
                        const imm2 = readPushU32(code, next_pc, n2);
                        try blk.reserve(&ops, allocator, pc, 6, 0, 2, 2);
                        try ops.append(allocator, .{ .op = .push_push, .b = @intCast(imm), .data = imm2 });
                        pc = @min(after_p2, code.len);
                        continue;
                    }
                }
            }

            try blk.reserve(&ops, allocator, pc, GasConstants.GasFastestStep, 0, 1, 1);
            try ops.append(allocator, .{ .op = .push_u32, .data = imm });
            pc = @min(next_pc, code.len);
            continue;
        }

        // PUSH5..PUSH32 (0x64..0x7f)
        if (b >= 0x64 and b <= 0x7f) {
            const n: usize = @as(usize, b - 0x60) + 1;
            const val = readPushU256(code, pc, n);
            const next_pc = pc + 1 + n;

            // Fuse `PUSH20 0xff..ff + AND` (Solidity address mask)
            if (val == ADDRESS_MASK_U256 and next_pc < code.len and code[next_pc] == 0x16) {
                try blk.reserve(&ops, allocator, pc, 6, 1, 1, 0);
                try ops.append(allocator, .{ .op = .push_and_addr, .data = @intCast(pc) });
                pc = next_pc + 1;
                continue;
            }

            try blk.reserve(&ops, allocator, pc, GasConstants.GasFastestStep, 0, 1, 1);
            if (val <= std.math.maxInt(u32)) {
                try ops.append(allocator, .{ .op = .push_u32, .data = @intCast(val) });
            } else {
                const pool_idx: u32 = @intCast(const_pool.items.len);
                try const_pool.append(allocator, val);
                try ops.append(allocator, .{ .op = .push_const, .data = pool_idx });
            }
            pc = @min(next_pc, code.len);
            continue;
        }

        // SWAP1 + POP / SWAP2 + POP / SWAP1 + SWAP2 / SWAP2 + SWAP1
        if ((b == 0x90 or b == 0x91) and pc + 1 < code.len) {
            const next_b = code[pc + 1];
            if (next_b == 0x50) {
                if (b == 0x90) {
                    try blk.reserve(&ops, allocator, pc, 5, 2, 0, -1);
                    try ops.append(allocator, .{ .op = .swap1_pop });
                } else {
                    try blk.reserve(&ops, allocator, pc, 5, 3, 0, -1);
                    try ops.append(allocator, .{ .op = .swap2_pop });
                }
                pc += 2;
                continue;
            }
            if (b == 0x90 and next_b == 0x91) {
                try blk.reserve(&ops, allocator, pc, 6, 3, 0, 0);
                try ops.append(allocator, .{ .op = .swap1_swap2 });
                pc += 2;
                continue;
            }
            if (b == 0x91 and next_b == 0x90) {
                try blk.reserve(&ops, allocator, pc, 6, 3, 0, 0);
                try ops.append(allocator, .{ .op = .swap2_swap1 });
                pc += 2;
                continue;
            }
        }

        // POP + POP (0x50 + 0x50)
        if (b == 0x50 and pc + 1 < code.len and code[pc + 1] == 0x50) {
            try blk.reserve(&ops, allocator, pc, 4, 2, 0, -2);
            try ops.append(allocator, .{ .op = .pop_pop });
            pc += 2;
            continue;
        }

        // In-block memory ops (MLOAD / MSTORE / MSTORE8)
        if (b == 0x51) {
            try blk.emitMem(&ops, allocator, pc, GasConstants.GasFastestStep, 1, 0, 0, .mload, 0, pc);
            pc += 1;
            continue;
        }
        if (b == 0x52) {
            try blk.emitMem(&ops, allocator, pc, GasConstants.GasFastestStep, 2, 0, -2, .mstore, 0, pc);
            pc += 1;
            continue;
        }
        if (b == 0x53) {
            try blk.emitMem(&ops, allocator, pc, GasConstants.GasFastestStep, 2, 0, -2, .mstore8, 0, pc);
            pc += 1;
            continue;
        }

        // Dynamic JUMP (0x56) / JUMPI (0x57): included at end of current basic block
        if (b == 0x56 or b == 0x57) {
            if (b == 0x56) {
                try blk.reserve(&ops, allocator, pc, GasConstants.GasMidStep, 1, 0, -1);
                try ops.append(allocator, .{ .op = .jump, .data = @intCast(pc) });
            } else {
                try blk.reserve(&ops, allocator, pc, GasConstants.GasSlowStep, 2, 0, -2);
                try ops.append(allocator, .{ .op = .jumpi, .data = @intCast(pc) });
            }
            blk.close(&ops);
            pc += 1;
            continue;
        }

        // Static pure stack/ALU/DUP/SWAP/POP/PC/PUSH0 opcodes
        if (classifyStaticOp(b, flags)) |info| {
            const delta = info.outputs - info.inputs;
            try blk.reserve(&ops, allocator, pc, info.gas, info.inputs, @max(delta, 0), delta);
            try ops.append(allocator, .{ .op = info.op, .a = info.arg, .data = @intCast(pc) });
            pc += 1;
            continue;
        }

        // Out-of-block dynamic opcodes: close static block first so gas/stack are exact
        blk.close(&ops);
        const dyn_op: Op = switch (b) {
            0x20 => .keccak256,
            0x54 => .sload,
            0x55 => .sstore,
            0x5e => if (flags.has_mcopy) .mcopy else .fallback,
            else => .fallback,
        };
        try ops.append(allocator, .{ .op = dyn_op, .data = @intCast(pc) });
        pc += 1;
    }

    blk.close(&ops);
    // Sentinel STOP so dispatch loop never checks `ip >= ops.len`
    try ops.append(allocator, .{ .op = .stop, .data = @intCast(code.len) });

    var compiled = CompiledCode{
        .ops = try ops.toOwnedSlice(allocator),
        .const_pool = &.{},
        .jumpdests = &.{},
        .flags = flags.asU8(),
    };

    errdefer compiled.deinit(allocator);
    compiled.const_pool = try const_pool.toOwnedSlice(allocator);
    compiled.jumpdests = try jumpdests.toOwnedSlice(allocator);

    // Patch pre-validated static jump targets. Invalid targets lower to `.bad_jump`
    // so hot taken jumps require zero validity checks at runtime.
    for (pending_jumps.items) |pj| {
        if (compiled.resolveJumpDest(pj.target_pc)) |target_ip| {
            compiled.ops[pj.inst_ip].data = target_ip;
        } else {
            const inst = &compiled.ops[pj.inst_ip];
            inst.b = switch (inst.op) {
                .push_jump => 0,
                .push_jumpi => 1,
                .iszero_push_jumpi => 2,
                .dup_iszero_push_jumpi => 3,
                .lt_push_jumpi => 4,
                .lt_iszero_push_jumpi => 5,
                .gt_iszero_push_jumpi => 6,
                .eq_push_jumpi => 7,
                .eq_iszero_push_jumpi => 8,
                else => 0,
            };
            inst.op = .bad_jump;
        }
    }

    return compiled;
}

/// Fixed 32-slot direct-mapped compiled-bytecode cache owned by an `Evm`'s general allocator.
/// Eliminates bytecode re-analysis across repeated CALL/STATICCALL frames and reused-Evm txs.
///
/// Displaced entries are parked in `evicted` rather than freed immediately so any active
/// ancestor frame executing `executeCompiled` retains valid `ops`, `const_pool`, and
/// `jumpdests` slices across nested CALLs; `reclaimEvicted` frees them once no frames are live.
pub const CodeCache = struct {
    pub const SLOTS = 32;

    entries: [SLOTS]CompiledCode = @splat(.{ .ops = &.{}, .const_pool = &.{}, .jumpdests = &.{} }),
    occupied: [SLOTS]bool = @as([SLOTS]bool, @splat(false)),
    /// Tracks first-seen hash per slot so large cold contracts run Tier-0 on call 1
    /// and tier up to `CompiledCode` on call 2 (zero cold compile tax).
    seen_hashes: [SLOTS]u64 = @as([SLOTS]u64, @splat(0)),
    evicted: std.ArrayListUnmanaged(CompiledCode) = .empty,

    pub const LookupResult = union(enum) {
        hit: *const CompiledCode,
        compile_now: u64,
        cold_skip: u64,
    };

    /// Fast lookup + 2-call tier-up policy.
    pub fn lookupOrTrack(self: *CodeCache, code: []const u8, hardfork: Hardfork) LookupResult {
        const flags = HardforkFlags.fromHardfork(hardfork).asU8();
        const h = std.hash.Wyhash.hash(flags, code);
        const slot_idx: usize = @intCast(h & (SLOTS - 1));

        if (self.occupied[slot_idx]) {
            const entry = &self.entries[slot_idx];
            if (entry.hash == h and entry.flags == flags and std.mem.eql(u8, entry.code_copy, code)) {
                return .{ .hit = entry };
            }
        }
        if (code.len <= EAGER_COMPILE_MAX_BYTES or self.seen_hashes[slot_idx] == h) {
            return .{ .compile_now = h };
        }
        self.seen_hashes[slot_idx] = h;
        return .{ .cold_skip = h };
    }

    pub fn getOrCompile(
        self: *CodeCache,
        allocator: std.mem.Allocator,
        code: []const u8,
        hardfork: Hardfork,
    ) !*const CompiledCode {
        const flags = HardforkFlags.fromHardfork(hardfork).asU8();
        const h = std.hash.Wyhash.hash(flags, code);
        const slot_idx: usize = @intCast(h & (SLOTS - 1));

        if (self.occupied[slot_idx]) {
            const entry = &self.entries[slot_idx];
            if (entry.hash == h and entry.flags == flags and std.mem.eql(u8, entry.code_copy, code)) {
                return entry;
            }
        }
        return self.compileAndInsert(allocator, code, hardfork, h);
    }

    pub fn compileAndInsert(
        self: *CodeCache,
        allocator: std.mem.Allocator,
        code: []const u8,
        hardfork: Hardfork,
        hash: u64,
    ) !*const CompiledCode {
        const slot_idx: usize = @intCast(hash & (SLOTS - 1));
        if (self.occupied[slot_idx]) {
            try self.evicted.ensureUnusedCapacity(allocator, 1);
        }

        var compiled = try compile(allocator, code, hardfork);
        errdefer compiled.deinit(allocator);
        compiled.code_copy = if (code.len > 0) try allocator.dupe(u8, code) else &.{};
        compiled.hash = hash;

        if (self.occupied[slot_idx]) {
            self.evicted.appendAssumeCapacity(self.entries[slot_idx]);
        }
        self.entries[slot_idx] = compiled;
        self.occupied[slot_idx] = true;
        return &self.entries[slot_idx];
    }

    /// Free all entries displaced during the previous transaction (must only be called when
    /// no frames are executing).
    pub fn reclaimEvicted(self: *CodeCache, allocator: std.mem.Allocator) void {
        if (self.evicted.items.len == 0) return;
        for (self.evicted.items) |*entry| {
            entry.deinit(allocator);
        }
        if (self.evicted.capacity > 64) {
            self.evicted.clearAndFree(allocator);
        } else {
            self.evicted.clearRetainingCapacity();
        }
    }

    /// Free all occupied cache slots and any parked evicted entries.
    pub fn deinit(self: *CodeCache, allocator: std.mem.Allocator) void {
        for (0..SLOTS) |i| {
            if (self.occupied[i]) {
                self.entries[i].deinit(allocator);
                self.occupied[i] = false;
            }
        }
        for (self.evicted.items) |*entry| {
            entry.deinit(allocator);
        }
        self.evicted.deinit(allocator);
    }
};

test "compiled_code fuses basic block gas, peak stack, and static jump targets" {
    const alloc = std.testing.allocator;
    // JUMPDEST(1), PUSH1 1(3), ADD(3), PUSH1 0(3), JUMPI(10) => gas = 20, min_stack = 1, max_growth = 1
    const code = [_]u8{ 0x5b, 0x60, 0x01, 0x01, 0x60, 0x00, 0x57 };
    var cc = try compile(alloc, &code, .PRAGUE);
    defer cc.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Inst));
    try std.testing.expectEqual(Op.begin_block, cc.ops[0].op);
    const meta = cc.ops[0].blockMeta();
    try std.testing.expectEqual(@as(u12, 20), meta.gas);
    try std.testing.expectEqual(@as(u6, 1), meta.min_stack);
    try std.testing.expectEqual(@as(u6, 1), meta.max_growth);
    try std.testing.expectEqual(Op.push_add, cc.ops[1].op);
    try std.testing.expectEqual(@as(u32, 1), cc.ops[1].data);
    try std.testing.expectEqual(Op.push_jumpi, cc.ops[2].op);
    try std.testing.expectEqual(@as(u32, 0), cc.ops[2].data); // points to JUMPDEST at ip=0
}

test "CodeCache parks evicted entries until reclaimEvicted and frees cleanly on deinit" {
    const alloc = std.testing.allocator;
    var cache = CodeCache{};
    defer cache.deinit(alloc);

    const flags = HardforkFlags.fromHardfork(.PRAGUE).asU8();
    const code_a = [_]u8{ 0x5b, 0x60, 0x01, 0x00 };
    const slot_a = std.hash.Wyhash.hash(flags, &code_a) & (CodeCache.SLOTS - 1);

    // Find a distinct bytecode `code_b` that maps to the exact same slot.
    var code_b_buf = [_]u8{ 0x60, 0x00, 0x5b, 0x00 };
    var found = false;
    for (0..256) |i| {
        code_b_buf[1] = @intCast(i);
        if ((std.hash.Wyhash.hash(flags, &code_b_buf) & (CodeCache.SLOTS - 1)) == slot_a) {
            found = true;
            break;
        }
    }
    try std.testing.expect(found);

    const entry_a = try cache.getOrCompile(alloc, &code_a, .PRAGUE);
    const a_ops = entry_a.ops;
    const a_jds = entry_a.jumpdests;
    try std.testing.expectEqual(@as(?u32, 0), resolveJumpDestSlice(a_jds, 0));

    // Evict slot_a with code_b: entry_a's slices must remain valid and unaliased.
    const entry_b = try cache.getOrCompile(alloc, &code_b_buf, .PRAGUE);
    try std.testing.expectEqual(@as(usize, 1), cache.evicted.items.len);
    try std.testing.expectEqual(@as(?u32, 0), resolveJumpDestSlice(a_jds, 0));
    try std.testing.expectEqual(@as(?u32, null), resolveJumpDestSlice(a_jds, 2));
    try std.testing.expectEqual(@as(?u32, null), entry_b.resolveJumpDest(0));
    try std.testing.expect(entry_b.resolveJumpDest(2) != null);
    try std.testing.expectEqual(Op.begin_block, a_ops[0].op);

    // Reclaim evicted entries after frame completion.
    cache.reclaimEvicted(alloc);
    try std.testing.expectEqual(@as(usize, 0), cache.evicted.items.len);
}

test "compiled code releases partially transferred output on allocation failure" {
    const Scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            // Include a destination and a wide immediate so every output slice is nonempty.
            const code = [_]u8{ 0x5b, 0x7f } ++ (@as([32]u8, @splat(0xab))) ++ [_]u8{0};
            var compiled = try compile(allocator, &code, .OSAKA);
            defer compiled.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 1), compiled.const_pool.len);
            try std.testing.expect(compiled.resolveJumpDest(0) != null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Scenario.run, .{});
}
