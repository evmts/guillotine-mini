/// Arithmetic opcode handlers for the EVM
const std = @import("std");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const u256_math = @import("../u256_math.zig");

/// Handlers struct - provides arithmetic operation handlers for a Frame type
/// The FrameType must implement the core frame interface (see frame_interface.zig):
/// popStack, peekStack, setStackTop, consumeGas (when charging gas)
/// and a field: pc (program counter)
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

        /// ADD opcode (0x01) - Addition with overflow wrapping
        pub fn add(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastestStep);
            const a = try frame.popStack();
            const b = try frame.peekStack(0);
            frame.setStackTop(a +% b);
            frame.pc += 1;
        }

        /// MUL opcode (0x02) - Multiplication with overflow wrapping
        pub fn mul(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastStep);
            const a = try frame.popStack();
            const b = try frame.peekStack(0);
            frame.setStackTop(a *% b);
            frame.pc += 1;
        }

        /// SUB opcode (0x03) - Subtraction with underflow wrapping
        pub fn sub(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastestStep);
            const top = try frame.popStack();
            const second = try frame.peekStack(0);
            frame.setStackTop(top -% second);
            frame.pc += 1;
        }

        /// DIV opcode (0x04) - Integer division (division by zero returns 0)
        pub fn div(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastStep);
            const top = try frame.popStack();
            const second = try frame.peekStack(0);
            frame.setStackTop(u256_math.div(top, second));
            frame.pc += 1;
        }

        /// SDIV opcode (0x05) - Signed integer division
        pub fn sdiv(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastStep);
            const top = try frame.popStack();
            const second = try frame.peekStack(0);
            frame.setStackTop(u256_math.sdiv(top, second));
            frame.pc += 1;
        }

        /// MOD opcode (0x06) - Modulo operation (mod by zero returns 0)
        pub fn mod(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastStep);
            const top = try frame.popStack();
            const second = try frame.peekStack(0);
            frame.setStackTop(u256_math.mod(top, second));
            frame.pc += 1;
        }

        /// SMOD opcode (0x07) - Signed modulo operation
        pub fn smod(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastStep);
            const top = try frame.popStack();
            const second = try frame.peekStack(0);
            frame.setStackTop(u256_math.smod(top, second));
            frame.pc += 1;
        }

        /// ADDMOD opcode (0x08) - Addition modulo n (mod by zero returns 0)
        pub fn addmod(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasMidStep);
            const a = try frame.popStack();
            const b = try frame.popStack();
            const n = try frame.peekStack(0);
            frame.setStackTop(u256_math.addmod(a, b, n));
            frame.pc += 1;
        }

        /// MULMOD opcode (0x09) - Multiplication modulo n (mod by zero returns 0)
        pub fn mulmod(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasMidStep);
            const a = try frame.popStack();
            const b = try frame.popStack();
            const n = try frame.peekStack(0);
            frame.setStackTop(u256_math.mulmod(a, b, n));
            frame.pc += 1;
        }

        /// EXP opcode (0x0a) - Exponential operation
        pub noinline fn exp(frame: *FrameType) FrameType.EvmError!void {
            const base = try frame.popStack();
            const exponent = try frame.peekStack(0);

            // Calculate dynamic gas cost based on exponent byte length in O(1) via @clz
            // Per EIP-160: GAS_EXP_BYTE * byte_length(exponent)
            const byte_len: u64 = if (exponent == 0)
                0
            else
                (@as(u64, 256 - @clz(exponent)) + 7) >> 3;
            // EIP-160 (Spurious Dragon) raised the EXP per-byte cost from 10 to 50.
            const exp_byte_cost: u64 = if (frame.hardfork.isAtLeast(.SPURIOUS_DRAGON)) 50 else 10;
            try charge(frame, GasConstants.GasSlowStep + exp_byte_cost * byte_len);

            frame.setStackTop(u256_math.exp(base, exponent));
            frame.pc += 1;
        }

        /// SIGNEXTEND opcode (0x0b) - Sign extension
        pub fn signextend(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastStep);
            const byte_index = try frame.popStack();
            const value = try frame.peekStack(0);
            frame.setStackTop(u256_math.signextend(byte_index, value));
            frame.pc += 1;
        }
    };
}

test "SDIV preserves the minimum signed word on overflow" {
    var helper = try @import("test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.withBytecode(&.{0x05});
    try helper.frame.pushStack(std.math.maxInt(u256));
    try helper.frame.pushStack(@as(u256, 1) << 255);
    try helper.frame.executeOpcode(0x05);
    try helper.assertStackTop(@as(u256, 1) << 255);
    try std.testing.expectEqual(@as(usize, 1), helper.frame.pc);
}
