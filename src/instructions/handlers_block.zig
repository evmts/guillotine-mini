/// Block context opcode handlers for the EVM
const std = @import("std");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const hardfork_hooks = @import("../hardfork_hooks.zig");
const u256_math = @import("../u256_math.zig");
const EvmcFrame = @import("../evmc_frame.zig");

/// Handlers struct - provides block context operation handlers for a Frame type
/// The FrameType must have methods: consumeGas, popStack, pushStack
/// and fields: pc (program counter), address, evm (EVM context)
pub fn Handlers(FrameType: type) type {
    return HandlersWithConfig(FrameType, .{});
}

/// `Handlers` with comptime `HandlerConfig`. `.charge_gas = false` removes every
/// `consumeGas` call so callers can meter gas themselves.
pub fn HandlersWithConfig(FrameType: type, comptime config: HandlerConfig) type {
    return struct {
        inline fn charge(frame: *FrameType, amount: u64) FrameType.EvmError!void {
            if (config.charge_gas) try frame.consumeGas(amount);
        }

        noinline fn pushBlockWord(frame: *FrameType, gas: u64, value: u256) FrameType.EvmError!void {
            try charge(frame, gas);
            try frame.pushStack(value);
            frame.pc += 1;
        }

        /// BLOCKHASH opcode (0x40) - Get hash of recent block
        pub noinline fn blockhash(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            try charge(frame, GasConstants.GasExtStep);

            const block_number = try frame.popStack();
            const current_block = evm.block_context.block_number;
            const max_block_number = block_number +| 256;
            var hash_value: u256 = 0;
            if (block_number < current_block and current_block <= max_block_number) {
                const index: usize = @intCast(current_block - block_number);
                if (EvmcFrame.get(evm)) |external| {
                    hash_value = external.blockHash(block_number);
                } else if (index > 0 and index <= evm.block_context.block_hashes.len) {
                    const block_hash = evm.block_context.block_hashes[evm.block_context.block_hashes.len - index];
                    hash_value = u256_math.readBe(&block_hash);
                }
            }
            try frame.pushStack(hash_value);
            frame.pc += 1;
        }

        /// COINBASE opcode (0x41) - Get block coinbase address
        pub fn coinbase(frame: *FrameType) FrameType.EvmError!void {
            return pushBlockWord(frame, GasConstants.GasQuickStep, primitives.Address.toU256(frame.getEvm().block_context.block_coinbase));
        }

        /// TIMESTAMP opcode (0x42) - Get block timestamp
        pub fn timestamp(frame: *FrameType) FrameType.EvmError!void {
            return pushBlockWord(frame, GasConstants.GasQuickStep, frame.getEvm().block_context.block_timestamp);
        }

        /// NUMBER opcode (0x43) - Get block number
        pub fn number(frame: *FrameType) FrameType.EvmError!void {
            return pushBlockWord(frame, GasConstants.GasQuickStep, frame.getEvm().block_context.block_number);
        }

        /// DIFFICULTY/PREVRANDAO opcode (0x44) - Get block difficulty or prevrandao
        pub fn difficulty(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            const val = if (evm.hardfork.isAtLeast(.MERGE))
                evm.block_context.block_prevrandao
            else
                evm.block_context.block_difficulty;
            return pushBlockWord(frame, GasConstants.GasQuickStep, val);
        }

        /// GASLIMIT opcode (0x45) - Get block gas limit
        pub fn gaslimit(frame: *FrameType) FrameType.EvmError!void {
            return pushBlockWord(frame, GasConstants.GasQuickStep, @as(u256, frame.getEvm().block_context.block_gas_limit));
        }

        /// CHAINID opcode (0x46) - Get chain ID (EIP-1344, Istanbul+)
        pub fn chainid(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (evm.hardfork.isBefore(.ISTANBUL)) return error.InvalidOpcode;
            return pushBlockWord(frame, GasConstants.GasQuickStep, evm.block_context.chain_id);
        }

        /// SELFBALANCE opcode (0x47) - Get balance of currently executing account (EIP-1884, Istanbul+)
        pub fn selfbalance(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (evm.hardfork.isBefore(.ISTANBUL)) return error.InvalidOpcode;
            return pushBlockWord(frame, GasConstants.GasFastStep, evm.get_balance(frame.address));
        }

        /// BASEFEE opcode (0x48) - Get base fee per gas (EIP-3198, London+)
        pub fn basefee(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (evm.hardfork.isBefore(.LONDON)) return error.InvalidOpcode;
            return pushBlockWord(frame, GasConstants.GasQuickStep, evm.block_context.block_base_fee);
        }

        /// BLOBHASH opcode (0x49) - Get versioned blob hash (EIP-4844, Cancun+)
        pub noinline fn blobhash(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (evm.hardfork.isBefore(.CANCUN)) return error.InvalidOpcode;

            try charge(frame, GasConstants.GasFastestStep);
            const index = try frame.popStack();
            var hash_value: u256 = 0;
            if (std.math.cast(usize, index)) |idx| {
                if (idx < evm.blob_versioned_hashes.len) {
                    hash_value = u256_math.readBe(&evm.blob_versioned_hashes[idx]);
                }
            }
            try frame.pushStack(hash_value);
            frame.pc += 1;
        }

        /// BLOBBASEFEE opcode (0x4a) - Get blob base fee (EIP-7516, Cancun+)
        pub fn blobbasefee(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (evm.hardfork.isBefore(.CANCUN)) return error.InvalidOpcode;
            return pushBlockWord(frame, GasConstants.GasQuickStep, evm.block_context.blob_base_fee);
        }

        /// SLOTNUM opcode (0x4b) - Get current beacon slot number (EIP-7843, Amsterdam+)
        pub fn slotnum(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (!hardfork_hooks.supportsAmsterdam(evm.hardfork)) return error.InvalidOpcode;
            const slot: u64 = if (comptime @hasField(@TypeOf(evm.block_context), "slot_num"))
                evm.block_context.slot_num
            else
                0;
            return pushBlockWord(frame, hardfork_hooks.SLOTNUM_GAS, @as(u256, slot));
        }
    };
}

test "BLOBHASH rejects indices above native pointer width" {
    var helper = try @import("test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.withBytecode(&.{0x49});
    try helper.frame.pushStack(@as(u256, 1) << 128);
    try helper.frame.executeOpcode(0x49);
    try helper.assertStackTop(0);
    try std.testing.expectEqual(@as(usize, 1), helper.frame.pc);
}
