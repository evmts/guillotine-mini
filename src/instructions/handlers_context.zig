/// Execution context opcode handlers for the EVM
const std = @import("std");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const Address = primitives.Address;
const hardfork_hooks = @import("../hardfork_hooks.zig");
const keccak_fast = @import("../keccak_fast.zig");
const u256_math = @import("../u256_math.zig");

/// Handlers struct - provides execution context operation handlers for a Frame type
/// The FrameType must have methods: consumeGas, popStack, pushStack, getEvm, memoryRange,
/// memoryRangeCost, copyToMemory
/// and fields: pc, address, caller, value, calldata, bytecode, return_data, hardfork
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

        /// True when a miss-aware `Evm` getter has requested host data the async
        /// transaction has not supplied yet. Evm types without async support never suspend.
        inline fn asyncPending(evm: anytype) bool {
            if (comptime @hasField(@TypeOf(evm.*), "async_restart_pending")) return evm.async_restart_pending;
            return false;
        }

        /// Copy gas: 3 per 32-byte word.
        fn copyGasCost(size: u32) u64 {
            return GasConstants.CopyGas * ((@as(u64, size) + 31) / 32);
        }

        /// Shared CALLDATACOPY / CODECOPY / EXTCODECOPY body after pops and `extra_cost`.
        /// A zero-length copy charges no expansion and ignores both offsets. Source bytes
        /// past the end of `src` (at any offset, including >= 2^64) read as zero.
        noinline fn copyPadded(frame: *FrameType, extra_cost: u64, dest_offset: u256, src_offset: u256, length: u256, src: []const u8) FrameType.EvmError!void {
            const range = try frame.memoryRange(dest_offset, length);
            const len: u32 = if (range) |r| r.len else 0;
            try charge(frame, extra_cost +| copyGasCost(len) +| frame.memoryRangeCost(range));
            if (range) |r| try frame.copyToMemory(r, src, src_offset);
            frame.pc += 1;
        }

        noinline fn pushQuickWord(frame: *FrameType, value: u256) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasQuickStep);
            try frame.pushStack(value);
            frame.pc += 1;
        }

        noinline fn extCodeAccessCost(evm: anytype, ext_addr: Address) FrameType.EvmError!u64 {
            const warm_cold_cost = try evm.accessAddress(ext_addr);
            if (evm.hardfork.isAtLeast(.BERLIN)) {
                return warm_cold_cost + hardfork_hooks.GasSchedule.forFork(evm.hardfork).extcode_extra;
            }
            return if (evm.hardfork.isAtLeast(.TANGERINE_WHISTLE)) 700 else 20;
        }

        /// ADDRESS opcode (0x30) - Get address of currently executing account
        pub fn address(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, primitives.Address.toU256(frame.address));
        }

        /// BALANCE opcode (0x31) - Get balance of an account
        pub noinline fn balance(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            const addr_int = try frame.popStack();
            const addr = Address.fromU256(addr_int);
            const warm_cold_cost = try evm.accessAddress(addr);
            const access_cost: u64 = if (evm.hardfork.isAtLeast(.BERLIN))
                warm_cold_cost
            else if (evm.hardfork.isAtLeast(.ISTANBUL))
                700
            else if (evm.hardfork.isAtLeast(.TANGERINE_WHISTLE))
                400
            else
                20;
            try charge(frame, access_cost);
            try frame.pushStack(evm.get_balance(addr));
            frame.pc += 1;
        }

        /// ORIGIN opcode (0x32) - Get execution origination address
        pub fn origin(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, primitives.Address.toU256(frame.getEvm().origin));
        }

        /// CALLER opcode (0x33) - Get caller address
        pub fn caller(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, primitives.Address.toU256(frame.caller));
        }

        /// CALLVALUE opcode (0x34) - Get deposited value by instruction/transaction responsible for this execution
        pub fn callvalue(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, frame.value);
        }

        /// CALLDATALOAD opcode (0x35) - Get input data of current environment
        pub noinline fn calldataload(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasFastestStep);
            const offset = try frame.popStack();
            var word: [32]u8 = @as([32]u8, @splat(0));
            if (offset < frame.calldata.len) {
                const start: usize = @intCast(offset);
                const n = @min(32, frame.calldata.len - start);
                @memcpy(word[0..n], frame.calldata[start..][0..n]);
            }
            try frame.pushStack(u256_math.readBe(&word));
            frame.pc += 1;
        }

        /// CALLDATASIZE opcode (0x36) - Get size of input data in current environment
        pub fn calldatasize(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, frame.calldata.len);
        }

        /// CALLDATACOPY opcode (0x37) - Copy input data in current environment to memory
        pub fn calldatacopy(frame: *FrameType) FrameType.EvmError!void {
            const dest_offset = try frame.popStack();
            const offset = try frame.popStack();
            const length = try frame.popStack();
            try copyPadded(frame, GasConstants.GasFastestStep, dest_offset, offset, length, frame.calldata);
        }

        /// CODESIZE opcode (0x38) - Get size of code running in current environment
        pub fn codesize(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, frame.bytecode.len());
        }

        /// CODECOPY opcode (0x39) - Copy code running in current environment to memory
        pub fn codecopy(frame: *FrameType) FrameType.EvmError!void {
            const dest_offset = try frame.popStack();
            const offset = try frame.popStack();
            const length = try frame.popStack();
            try copyPadded(frame, GasConstants.GasFastestStep, dest_offset, offset, length, frame.bytecode.code);
        }

        /// GASPRICE opcode (0x3a) - Get price of gas in current environment
        pub fn gasprice(frame: *FrameType) FrameType.EvmError!void {
            return pushQuickWord(frame, frame.getEvm().gas_price);
        }

        /// EXTCODESIZE opcode (0x3b) - Get size of an account's code
        pub noinline fn extcodesize(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            const ext_addr = primitives.Address.fromU256(try frame.popStack());
            try charge(frame, try extCodeAccessCost(evm, ext_addr));
            const code = evm.get_raw_code(ext_addr);
            if (asyncPending(evm)) return error.NeedAsyncData;
            try frame.pushStack(code.len);
            frame.pc += 1;
        }

        /// EXTCODECOPY opcode (0x3c) - Copy an account's code to memory
        pub noinline fn extcodecopy(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            const ext_addr = primitives.Address.fromU256(try frame.popStack());
            const dest_offset = try frame.popStack();
            const offset = try frame.popStack();
            const size = try frame.popStack();
            const access_cost = try extCodeAccessCost(evm, ext_addr);
            const code = evm.get_raw_code(ext_addr);
            if (asyncPending(evm)) return error.NeedAsyncData;
            try copyPadded(frame, access_cost, dest_offset, offset, size, code);
        }

        /// RETURNDATASIZE opcode (0x3d) - Get size of output data from the previous call
        pub fn returndatasize(frame: *FrameType) FrameType.EvmError!void {
            if (frame.getEvm().hardfork.isBefore(.BYZANTIUM)) return error.InvalidOpcode;
            return pushQuickWord(frame, frame.return_data.len);
        }

        /// RETURNDATACOPY opcode (0x3e) - Copy output data from the previous call to memory
        pub noinline fn returndatacopy(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            // EIP-211: RETURNDATACOPY was introduced in Byzantium hardfork
            if (evm.hardfork.isBefore(.BYZANTIUM)) return error.InvalidOpcode;

            const dest_offset = try frame.popStack();
            const offset = try frame.popStack();
            const length = try frame.popStack();

            const range = try frame.memoryRange(dest_offset, length);
            const len: u32 = if (range) |r| r.len else 0;
            try charge(frame, GasConstants.GasFastestStep +| copyGasCost(len) +| frame.memoryRangeCost(range));

            // EIP-211: reading past the end of the return data is an exceptional halt,
            // even for a zero-length copy.
            const rd_len = frame.return_data.len;
            if (offset > rd_len or length > rd_len - @as(usize, @intCast(offset))) {
                return error.OutOfBounds;
            }

            if (range) |r| try frame.copyToMemory(r, frame.return_data, offset);
            frame.pc += 1;
        }

        /// EXTCODEHASH opcode (0x3f) - Get hash of an account's code
        pub noinline fn extcodehash(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (evm.hardfork.isBefore(.CONSTANTINOPLE)) return error.InvalidOpcode;

            const ext_addr = primitives.Address.fromU256(try frame.popStack());
            const warm_cold_cost = try evm.accessAddress(ext_addr);
            const access_cost: u64 = if (evm.hardfork.isAtLeast(.BERLIN))
                warm_cold_cost
            else if (evm.hardfork.isAtLeast(.ISTANBUL))
                700
            else
                400;
            try charge(frame, access_cost);

            const code = evm.get_raw_code(ext_addr);
            if (asyncPending(evm)) return error.NeedAsyncData;

            var result: u256 = 0;
            if (code.len == 0) {
                const is_empty = evm.accountIsEmpty(ext_addr);
                if (asyncPending(evm)) return error.NeedAsyncData;
                if (!is_empty and evm.accountExists(ext_addr)) {
                    result = keccak_fast.EMPTY_HASH_WORD;
                }
            } else {
                result = keccak_fast.keccak256Word(code);
            }
            try frame.pushStack(result);
            frame.pc += 1;
        }

        /// GAS opcode (0x5a) - Get the amount of available gas
        pub fn gas(frame: *FrameType) FrameType.EvmError!void {
            try charge(frame, GasConstants.GasQuickStep);
            try frame.pushStack(@intCast(frame.gas_remaining));
            frame.pc += 1;
        }
    };
}

test "CALLDATALOAD zero pads an offset beyond host address space" {
    var helper = try @import("test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.withBytecode(&.{0x35});
    try helper.frame.pushStack(std.math.maxInt(u256));
    try helper.frame.executeOpcode(0x35);
    try helper.assertStackTop(0);
    try std.testing.expectEqual(@as(usize, 1), helper.frame.pc);
}
