//! EIP-8141 Frame Transaction opcode handlers for Guillotine Mini.
//! Compact single-dispatch implementation keeping `guillotine_mini_core.wasm`
//! well within its strict byte budget.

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

        pub fn exec(frame: *FrameType, op: u8) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (comptime !@hasField(@TypeOf(evm.*), "frame_tx")) return error.InvalidOpcode;
            const frame_tx: *FrameTxState = evm.frame_tx orelse return error.InvalidOpcode;

            if (op == 0xAA) {
                const offset = try frame.popStack();
                const length = try frame.popStack();
                const scope_word = try frame.popStack();
                if (scope_word > 2) return error.InvalidOpcode;
                const range = try frame.memoryRange(offset, length);
                try charge(frame, frame.memoryRangeCost(range));
                if (range) |r| {
                    try frame.expandMemory(r.end);
                    frame.output = try frame.readMemoryAlloc(evm.tx_arena.allocator(), r);
                } else {
                    frame.output = &.{};
                }
                try frame_tx.applyApprove(@intCast(scope_word), frame.address, frame.call_depth);
                frame.stopped = true;
                return;
            }

            try charge(frame, if (op == 0xB0 or op == 0xB1 or op == 0xB5) GasConstants.GasQuickStep else GasConstants.GasFastestStep);
            const a = try frame.popStack();

            switch (op) {
                0xB0 => try frame.pushStack(frame_tx.readTxParam(a)),
                0xB1 => try frame.pushStack(frame_tx.readTxParamSize(a)),
                0xB5 => try frame.pushStack(frame_tx.readFrameParam(a, try frame.popStack())),
                0xB3 => {
                    const offset = try frame.popStack();
                    const data = frame_tx.readFrameData(a);
                    var word: u256 = 0;
                    if (offset < data.len) {
                        const off: usize = @intCast(offset);
                        var buf = [_]u8{0} ** 32;
                        const avail = @min(32, data.len - off);
                        @memcpy(buf[0..avail], data[off .. off + avail]);
                        word = std.mem.readInt(u256, &buf, .big);
                    }
                    try frame.pushStack(word);
                },
                0xB2, 0xB4 => {
                    const dest_offset = try frame.popStack();
                    const src_offset = try frame.popStack();
                    const length = try frame.popStack();
                    var param_word: [32]u8 = undefined;
                    const src: []const u8 = if (op == 0xB2) blk: {
                        std.mem.writeInt(u256, &param_word, frame_tx.readTxParam(a), .big);
                        break :blk &param_word;
                    } else frame_tx.readFrameData(a);
                    const range = try frame.memoryRange(dest_offset, length);
                    const len_u32: u32 = if (range) |r| r.len else 0;
                    const words: u64 = (@as(u64, len_u32) + 31) / 32;
                    try charge(frame, words * GasConstants.CopyGas +| frame.memoryRangeCost(range));
                    if (range) |r| try frame.copyToMemory(r, src, src_offset);
                },
                else => return error.InvalidOpcode,
            }
            frame.pc += 1;
        }

        pub fn approve(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xAA);
        }
        pub fn txparamload(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB0);
        }
        pub fn txparamsize(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB1);
        }
        pub fn txparamcopy(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB2);
        }
        pub fn framedataload(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB3);
        }
        pub fn framedatacopy(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB4);
        }
        pub fn frameparam(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB5);
        }
    };
}
