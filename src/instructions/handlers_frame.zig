//! EIP-8141 Frame Transaction opcode handlers for Guillotine Mini.
//!
//! Implements the Bogotá (Hegotá) native account abstraction opcodes:
//! - `0xAA` APPROVE       (3 -> 0)
//! - `0xB0` TXPARAMLOAD   (1 -> 1)
//! - `0xB1` TXPARAMSIZE   (1 -> 1)
//! - `0xB2` TXPARAMCOPY   (4 -> 0)
//! - `0xB3` FRAMEDATALOAD (2 -> 1)
//! - `0xB4` FRAMEDATACOPY (4 -> 0)
//! - `0xB5` FRAMEPARAM    (2 -> 1)

const std = @import("std");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const FrameTxState = @import("../frame_tx_state.zig").FrameTxState;

pub fn Handlers(FrameType: type) type {
    return HandlersWithConfig(FrameType, .{});
}

pub fn HandlersWithConfig(FrameType: type, comptime config: HandlerConfig) type {
    return struct {
        inline fn charge(frame: *FrameType, amount: u64) FrameType.EvmError!void {
            if (config.charge_gas) try frame.consumeGas(amount);
        }

        fn getFrameTx(frame: *FrameType) FrameType.EvmError!*FrameTxState {
            const evm = frame.getEvm();
            if (comptime !@hasField(@TypeOf(evm.*), "frame_tx")) return error.InvalidOpcode;
            return evm.frame_tx orelse return error.InvalidOpcode;
        }

        fn readPaddedWord(data: []const u8, offset_word: u256) u256 {
            if (offset_word >= data.len) return 0;
            const off: usize = @intCast(offset_word);
            var buf = [_]u8{0} ** 32;
            const avail = @min(32, data.len - off);
            @memcpy(buf[0..avail], data[off .. off + avail]);
            return std.mem.readInt(u256, &buf, .big);
        }

        fn copyPaddedToMemory(
            frame: *FrameType,
            dest_offset: u256,
            src_offset: u256,
            length: u256,
            src: []const u8,
        ) FrameType.EvmError!void {
            const range = try frame.memoryRange(dest_offset, length);
            const len_u32: u32 = if (range) |r| r.len else 0;
            const words: u64 = (@as(u64, len_u32) + 31) / 32;
            const copy_gas = words * GasConstants.CopyGas;
            try charge(frame, copy_gas +| frame.memoryRangeCost(range));
            if (range) |r| try frame.copyToMemory(r, src, src_offset);
        }

        /// APPROVE (0xAA): stack [offset, length, scope] -> []
        pub fn approve(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            const offset = try frame.popStack();
            const length = try frame.popStack();
            const scope_word = try frame.popStack();
            if (scope_word > 2) return error.InvalidOpcode;

            const range = try frame.memoryRange(offset, length);
            try charge(frame, frame.memoryRangeCost(range));
            if (range) |r| {
                try frame.expandMemory(r.end);
                const alloc = frame.getEvm().tx_arena.allocator();
                frame.output = try frame.readMemoryAlloc(alloc, r);
            } else {
                frame.output = &.{};
            }

            try frame_tx.applyApprove(@intCast(scope_word), frame.address, frame.call_depth);
            frame.stopped = true;
        }

        /// TXPARAMLOAD (0xB0): stack [param_id] -> [value]
        pub fn txparamload(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            try charge(frame, GasConstants.GasQuickStep);
            const param_id = try frame.popStack();
            try frame.pushStack(frame_tx.readTxParam(param_id));
            frame.pc += 1;
        }

        /// TXPARAMSIZE (0xB1): stack [param_id] -> [size]
        pub fn txparamsize(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            try charge(frame, GasConstants.GasQuickStep);
            const param_id = try frame.popStack();
            try frame.pushStack(frame_tx.readTxParamSize(param_id));
            frame.pc += 1;
        }

        /// TXPARAMCOPY (0xB2): stack [param_id, dest_offset, offset, size] -> []
        pub fn txparamcopy(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            try charge(frame, GasConstants.GasFastestStep);
            const param_id = try frame.popStack();
            const dest_offset = try frame.popStack();
            const src_offset = try frame.popStack();
            const length = try frame.popStack();
            const val = frame_tx.readTxParam(param_id);
            var word: [32]u8 = undefined;
            std.mem.writeInt(u256, &word, val, .big);
            try copyPaddedToMemory(frame, dest_offset, src_offset, length, &word);
            frame.pc += 1;
        }

        /// FRAMEDATALOAD (0xB3): stack [frame_idx, offset] -> [word]
        pub fn framedataload(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            try charge(frame, GasConstants.GasFastestStep);
            const frame_idx = try frame.popStack();
            const offset = try frame.popStack();
            const data = frame_tx.readFrameData(frame_idx);
            try frame.pushStack(readPaddedWord(data, offset));
            frame.pc += 1;
        }

        /// FRAMEDATACOPY (0xB4): stack [frame_idx, dest_offset, offset, size] -> []
        pub fn framedatacopy(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            try charge(frame, GasConstants.GasFastestStep);
            const frame_idx = try frame.popStack();
            const dest_offset = try frame.popStack();
            const src_offset = try frame.popStack();
            const length = try frame.popStack();
            const data = frame_tx.readFrameData(frame_idx);
            try copyPaddedToMemory(frame, dest_offset, src_offset, length, data);
            frame.pc += 1;
        }

        /// FRAMEPARAM (0xB5): stack [frame_idx, field_id] -> [value]
        pub fn frameparam(frame: *FrameType) FrameType.EvmError!void {
            const frame_tx = try getFrameTx(frame);
            try charge(frame, GasConstants.GasQuickStep);
            const frame_idx = try frame.popStack();
            const field_id = try frame.popStack();
            try frame.pushStack(frame_tx.readFrameParam(frame_idx, field_id));
            frame.pc += 1;
        }
    };
}
