//! EIP-8141 Frame Transaction execution state for Guillotine Mini.
//!
//! Mirrors Guillotine's `src/frame/frame_tx_state.zig` 1:1 (identical `TXPARAM` 0x00..0x0a,
//! `FRAMEPARAM` 0..3, `APPROVE` authority/depth checks, and `VERIFY` calldata masking) so
//! differential testing and browser WASM playgrounds share exact semantics.

const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address.Address;

pub const MAX_FRAMES: usize = 64;
pub const MAX_VERIFY_GAS: u64 = 5_000_000;
pub const ENTRY_POINT_ADDRESS: Address = Address.fromU256(0xaa);
pub const EIP8250_NONCE_MANAGER: Address = Address.fromU256(0x8250);

/// EIP-8141 frame execution modes.
pub const FrameMode = enum(u8) {
    default = 0,
    verify = 1,
    sender = 2,
};

/// Single frame descriptor inside a Type 0x06 Frame Transaction.
pub const TxFrame = struct {
    mode: FrameMode = .default,
    target: Address = primitives.ZERO_ADDRESS,
    gas_limit: u64 = 0,
    data: []const u8 = &.{},
};

/// EIP-8288 post-quantum proof aggregation claim attached to a Type 0x06 transaction.
pub const Eip8288Claim = struct {
    scheme: u8,
    data_hash: [32]u8,
    vk_hash: [32]u8,
};

/// EIP-8141 approval scopes accepted by the `APPROVE` (`0xAA`) opcode.
pub const ApproveScope = enum(u8) {
    execution = 0,
    payment = 1,
    both = 2,
};

/// Transaction-scoped EIP-8141 state attached to `Evm` while executing a Type 0x06 tx.
pub const FrameTxState = struct {
    tx_type: u8 = 0x06,
    sender: Address,
    nonce_key: u192 = 0,
    nonce_seq: u64 = 0,
    max_priority_fee_per_gas: u256 = 0,
    max_fee_per_gas: u256 = 0,
    max_fee_per_blob_gas: u256 = 0,
    signing_hash: [32]u8 = [_]u8{0} ** 32,
    frames: []const TxFrame,
    frame_statuses: []u8,
    current_frame_index: usize = 0,
    execution_approved: bool = false,
    payment_approved: bool = false,
    payer: ?Address = null,
    approved_in_current_frame: bool = false,
    claims: []const Eip8288Claim = &.{},

    pub fn currentFrame(self: *const FrameTxState) ?TxFrame {
        if (self.current_frame_index >= self.frames.len) return null;
        return self.frames[self.current_frame_index];
    }

    pub fn keyedNonce(self: *const FrameTxState) u256 {
        return (@as(u256, self.nonce_key) << 64) | @as(u256, self.nonce_seq);
    }

    /// Apply EIP-8141 `APPROVE(scope)` inside a top-level `VERIFY` frame with strict authority:
    /// - `call_depth == 0` (no nested calls)
    /// - `current_frame.mode == .verify`
    /// - `executing_address == current_frame.target`
    /// - Execution scope (`0` or `2`) requires `current_frame.target == tx.sender`
    /// - Monotonic: re-approving an already-set bit fails with `error.InvalidOpcode`.
    pub fn applyApprove(
        self: *FrameTxState,
        scope_u8: u8,
        executing_address: Address,
        call_depth: u32,
    ) error{InvalidOpcode}!void {
        if (call_depth != 0) return error.InvalidOpcode;
        const frame = self.currentFrame() orelse return error.InvalidOpcode;
        if (frame.mode != .verify) return error.InvalidOpcode;
        if (!executing_address.equals(frame.target)) return error.InvalidOpcode;

        const scope: ApproveScope = switch (scope_u8) {
            0 => .execution,
            1 => .payment,
            2 => .both,
            else => return error.InvalidOpcode,
        };

        switch (scope) {
            .execution => {
                if (!frame.target.equals(self.sender)) return error.InvalidOpcode;
                if (self.execution_approved) return error.InvalidOpcode;
                self.execution_approved = true;
            },
            .payment => {
                if (self.payment_approved) return error.InvalidOpcode;
                self.payment_approved = true;
                self.payer = frame.target;
            },
            .both => {
                if (!frame.target.equals(self.sender)) return error.InvalidOpcode;
                if (self.execution_approved or self.payment_approved) return error.InvalidOpcode;
                self.execution_approved = true;
                self.payment_approved = true;
                self.payer = frame.target;
            },
        }
        self.approved_in_current_frame = true;
    }

    /// Canonical EIP-8141 `TXPARAMLOAD` scalar lookup (identical to Guillotine `src/frame/frame_tx_state.zig`).
    pub fn readTxParam(self: *const FrameTxState, param_id: u256) u256 {
        if (param_id > 0x0a) return 0;
        return switch (@as(u8, @intCast(param_id))) {
            0x00 => @as(u256, self.tx_type),
            0x01 => self.keyedNonce(),
            0x02 => addressToU256(self.sender),
            0x03 => self.max_priority_fee_per_gas,
            0x04 => self.max_fee_per_gas,
            0x05 => self.max_fee_per_blob_gas,
            0x06 => @as(u256, self.frames.len),
            0x07 => @as(u256, self.current_frame_index),
            0x08 => std.mem.readInt(u256, &self.signing_hash, .big),
            0x09 => (@as(u256, @intFromBool(self.payment_approved)) << 1) | @as(u256, @intFromBool(self.execution_approved)),
            0x0a => @as(u256, self.claims.len),
            else => 0,
        };
    }

    pub fn readTxParamSize(_: *const FrameTxState, param_id: u256) u256 {
        return if (param_id <= 0x0a) 32 else 0;
    }

    pub fn readFrameData(self: *const FrameTxState, frame_idx: u256) []const u8 {
        if (frame_idx >= self.frames.len) return &.{};
        const idx: usize = @intCast(frame_idx);
        const frame = self.frames[idx];
        // EIP-8141: VERIFY frame calldata is masked from other frames.
        if (frame.mode == .verify and idx != self.current_frame_index) return &.{};
        return frame.data;
    }

    /// Read metadata for frame `frame_idx`: 0=mode, 1=target, 2=gas_limit, 3=status (matches Guillotine).
    pub fn readFrameParam(self: *const FrameTxState, frame_idx: u256, field_id: u256) u256 {
        if (frame_idx >= self.frames.len or field_id > 3) return 0;
        const idx: usize = @intCast(frame_idx);
        const frame = self.frames[idx];
        return switch (@as(u8, @intCast(field_id))) {
            0 => @as(u256, @intFromEnum(frame.mode)),
            1 => addressToU256(frame.target),
            2 => @as(u256, frame.gas_limit),
            3 => if (idx < self.frame_statuses.len) @as(u256, self.frame_statuses[idx]) else 0,
            else => 0,
        };
    }
};

fn addressToU256(addr: Address) u256 {
    var word = [_]u8{0} ** 32;
    @memcpy(word[12..32], &addr.bytes);
    return std.mem.readInt(u256, &word, .big);
}

test "FrameTxState monotonic APPROVE, authority checks, and VERIFY data masking" {
    const testing = std.testing;
    const sender = Address.fromU256(0x1111);
    const sponsor = Address.fromU256(0x5555);
    const target = Address.fromU256(0x2222);
    const frames = [_]TxFrame{
        .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = "secret-pq-sig" },
        .{ .mode = .verify, .target = sponsor, .gas_limit = 100_000, .data = "sponsor-sig" },
        .{ .mode = .sender, .target = target, .gas_limit = 50_000, .data = "calldata" },
    };
    var statuses = [_]u8{ 0, 0, 0 };
    var state = FrameTxState{
        .sender = sender,
        .nonce_key = 3,
        .nonce_seq = 9,
        .frames = &frames,
        .frame_statuses = &statuses,
    };

    try testing.expectEqual(@as(u256, (3 << 64) | 9), state.readTxParam(0x01));
    try testing.expectEqualStrings("secret-pq-sig", state.readFrameData(0));

    // Nested call or wrong address must fail.
    try testing.expectError(error.InvalidOpcode, state.applyApprove(0, sender, 1));
    try testing.expectError(error.InvalidOpcode, state.applyApprove(0, target, 0));

    // Sender approves execution (scope 0).
    try state.applyApprove(0, sender, 0);
    try testing.expect(state.execution_approved);
    try testing.expect(!state.payment_approved);
    try testing.expectError(error.InvalidOpcode, state.applyApprove(0, sender, 0));

    // Sponsor frame cannot approve execution (target != sender), but CAN approve payment (scope 1).
    state.current_frame_index = 1;
    state.approved_in_current_frame = false;
    try testing.expectError(error.InvalidOpcode, state.applyApprove(0, sponsor, 0));
    try testing.expectError(error.InvalidOpcode, state.applyApprove(2, sponsor, 0));
    try state.applyApprove(1, sponsor, 0);
    try testing.expect(state.payment_approved);
    try testing.expect(state.payer.?.equals(sponsor));
    try testing.expectEqual(@as(u256, 3), state.readTxParam(0x09));

    // SENDER frame masks VERIFY calldata and forbids APPROVE.
    state.current_frame_index = 2;
    try testing.expectEqual(@as(usize, 0), state.readFrameData(0).len);
    try testing.expectEqualStrings("calldata", state.readFrameData(2));
    try testing.expectError(error.InvalidOpcode, state.applyApprove(0, sender, 0));
}
