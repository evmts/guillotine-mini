/// Log opcode handlers for the EVM (LOG0-LOG4)
const std = @import("std");
const EvmcFrame = @import("../evmc_frame.zig");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const call_result = @import("../call_result.zig");
const u256_math = @import("../u256_math.zig");

/// Calculate LOG operation gas cost
inline fn logGasCost(topic_count: u8, data_size: u32) u64 {
    const base_cost = GasConstants.LogGas;
    const topic_cost = @as(u64, topic_count) * GasConstants.LogTopicGas;
    const data_cost = @as(u64, data_size) * GasConstants.LogDataGas;
    return base_cost + topic_cost + data_cost;
}

/// Handlers struct - provides log operation handlers for a Frame type
/// The FrameType must have methods: consumeGas, popStack, getEvm, memoryRange,
/// memoryRangeCost, expandMemory, readMemoryAlloc
/// and fields: pc, address, frame_id, is_static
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

        /// LOG0-LOG4 opcodes (0xa0-0xa4) - Emit log entries with 0-4 indexed topics
        /// Takes opcode as parameter to determine topic count (0xa0=LOG0, 0xa1=LOG1, etc.)
        pub fn log(frame: *FrameType, opcode: u8) FrameType.EvmError!void {
            // EIP-214: LOG opcodes cannot be executed in static call context
            if (frame.is_static) return error.StaticCallViolation;

            const topic_count = opcode - 0xa0;
            const offset = try frame.popStack();
            const length = try frame.popStack();

            // Pop every operand first (execution-specs order), so a short stack is a
            // StackUnderflow even when the memory range is unpayable.
            var topics_tmp: [4]u256 = undefined;
            for (topics_tmp[0..topic_count]) |*topic| topic.* = try frame.popStack();

            // Gas cost + memory expansion for log data. Zero-length data ignores the offset.
            const range = try frame.memoryRange(offset, length);
            const length_u32: u32 = if (range) |r| r.len else 0;
            try charge(frame, logGasCost(topic_count, length_u32) +| frame.memoryRangeCost(range));
            if (range) |r| try frame.expandMemory(r.end);

            const evm = frame.getEvm();
            // Logs live for one transaction: allocate them in the transaction arena.
            const alloc = if (comptime @hasField(@TypeOf(evm.*), "tx_arena"))
                evm.tx_arena.allocator()
            else
                evm.arena.allocator();

            const data_slice: []u8 = if (range) |r| try frame.readMemoryAlloc(alloc, r) else &[_]u8{};
            const topics_slice: []u256 = if (topic_count > 0) try alloc.dupe(u256, topics_tmp[0..topic_count]) else &[_]u256{};

            if (EvmcFrame.get(evm)) |external| {
                external.emitLog(frame.address, topics_slice, data_slice);
            } else try evm.logs.append(alloc, call_result.Log{
                .address = frame.address,
                .topics = topics_slice,
                .data = data_slice,
            });
            if (evm.inspector) |sink| {
                @branchHint(.unlikely);
                var topics: [4][32]u8 = undefined;
                for (topics_slice, 0..) |topic, index| u256_math.writeBe(&topics[index], topic);
                sink.onLog(.{
                    .frame_id = frame.frame_id,
                    .address = frame.address,
                    .topics = topics[0..topic_count],
                    .data = data_slice,
                });
            }

            frame.pc += 1;
        }
    };
}

test "LOG4 rejects static execution before modifying state" {
    var helper = try @import("test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.withBytecode(&.{0xa4});
    helper.withStaticCall(true);
    try helper.frame.pushStack(17);
    try std.testing.expectError(error.StaticCallViolation, helper.frame.executeOpcode(0xa4));
    try helper.assertStackTop(17);
}
