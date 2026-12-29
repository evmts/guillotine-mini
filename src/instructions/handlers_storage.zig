/// Storage opcode handlers for the EVM
const std = @import("std");
const EvmcFrame = @import("../evmc_frame.zig");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const hardfork_hooks = @import("../hardfork_hooks.zig");

/// Handlers struct - provides storage operation handlers for a Frame type
/// The FrameType must have methods: consumeGas, popStack, pushStack, getEvm
/// and fields: pc, address, is_static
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

        /// Withdraw a previously granted refund.
        ///
        /// With a signed (i64) refund counter the subtraction is unconditional, matching
        /// execution-specs, where the counter may go negative mid-transaction. With the
        /// legacy u64 counter it clamps at zero instead of underflowing.
        inline fn subRefund(evm: anytype, amount: u64) void {
            if (comptime @TypeOf(evm.gas_refund) == i64) {
                evm.sub_refund(amount);
            } else if (evm.gas_refund >= amount) {
                evm.gas_refund -= amount;
            } else {
                evm.gas_refund = 0;
            }
        }

        /// Async storage (Contract C): make sure the slot under the stack top is loaded
        /// BEFORE any pop, warm-up or gas charge, so a `NeedAsyncData` yield leaves the
        /// frame untouched and the opcode re-executes cleanly on resume.
        inline fn ensureTopSlotLoaded(frame: *FrameType, evm: anytype, needed: usize) FrameType.EvmError!void {
            if (frame.stack.items.len < needed) return error.StackUnderflow;
            if (comptime @hasDecl(@TypeOf(evm.storage), "ensureSlotLoaded")) {
                const key = try frame.peekStack(0);
                try evm.storage.ensureSlotLoaded(frame.address, key);
            }
        }

        /// The slot's value at transaction start. An EVMC host performs the write here,
        /// because its answer sets the price.
        inline fn originalValue(frame: *FrameType, evm: anytype, key: u256, current: u256, value: u256) u256 {
            if (EvmcFrame.get(evm)) |external| return external.setStorage(frame.address, key, current, value);
            return if (evm.hardfork.isAtLeast(.ISTANBUL)) evm.storage.get_original(frame.address, key) else 0;
        }

        inline fn store(frame: *FrameType, evm: anytype, key: u256, current: u256, value: u256) FrameType.EvmError!void {
            if (EvmcFrame.get(evm) == null) try evm.storage.set(frame.address, key, value);
            try evm.observeStorage(frame, key, current, value, false);
        }

        /// SLOAD opcode (0x54) - Load word from storage
        pub noinline fn sload(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();
            try ensureTopSlotLoaded(frame, evm, 1);
            const key = try frame.popStack();

            // EIP-2929: charge warm/cold storage access cost and warm the slot
            const access_cost = try evm.accessStorageSlot(frame.address, key);
            // Access cost already includes the full SLOAD gas cost (100 for warm, 2100 for cold)
            try charge(frame, access_cost);

            const value = try evm.storage.get(frame.address, key);
            try frame.pushStack(value);
            try evm.observeStorage(frame, key, value, value, true);
            frame.pc += 1;
        }

        /// EIP-8038 / EIP-8037 Amsterdam SSTORE metering and refund logic.
        noinline fn sstoreAmsterdam(
            frame: *FrameType,
            evm: anytype,
            key: u256,
            value: u256,
            current_value: u256,
        ) FrameType.EvmError!void {
            const schedule = hardfork_hooks.GasSchedule.forFork(evm.hardfork);
            const access_cost = try evm.accessStorageSlot(frame.address, key);
            const original_value = originalValue(frame, evm, key, current_value, value);
            const is_cold = access_cost == schedule.cold_storage_access;

            const base_access = if (is_cold) schedule.cold_storage_access else schedule.warm_access;
            const is_clean_write = original_value == current_value and current_value != value;
            const exec_gas = base_access + if (is_clean_write) schedule.storage_write else 0;
            const state_gas: u64 = if (original_value == 0 and current_value == 0 and value != 0)
                schedule.storage_set.state
            else
                0;

            try charge(frame, exec_gas);
            if (config.charge_gas and state_gas > 0) {
                try frame.chargeStateGas(state_gas);
            }

            if (current_value != value) {
                if (original_value != 0 and current_value != 0 and value == 0) {
                    evm.add_refund(schedule.storage_clear_refund);
                }
                if (original_value != 0 and current_value == 0) {
                    subRefund(evm, schedule.storage_clear_refund);
                }
                if (original_value == value) {
                    evm.add_refund(schedule.storage_write);
                    if (original_value == 0 and config.charge_gas) {
                        frame.refundStateGas(schedule.storage_set.state);
                    }
                }
            }

            try store(frame, evm, key, current_value, value);
            frame.pc += 1;
        }

        /// SSTORE opcode (0x55) - Save word to storage
        pub noinline fn sstore(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-214: SSTORE cannot modify state in static call context
            if (frame.is_static) return error.StaticCallViolation;

            if (frame.stack.items.len < 2) return error.StackUnderflow;

            const is_istanbul = evm.hardfork.isAtLeast(.ISTANBUL);
            // EIP-2200 (Istanbul+): SSTORE requires more than GAS_CALL_STIPEND (2300) gas.
            if (is_istanbul and frame.gas_remaining <= GasConstants.SstoreSentryGas) {
                if (config.charge_gas) return frame.consumeGas(GasConstants.SstoreSentryGas + 1);
                frame.gas_remaining = 0;
                return error.OutOfGas;
            }

            try ensureTopSlotLoaded(frame, evm, 2);

            const key = try frame.popStack();
            const value = try frame.popStack();
            const current_value = try evm.storage.get(frame.address, key);

            if (hardfork_hooks.supportsAmsterdam(evm.hardfork)) {
                return sstoreAmsterdam(frame, evm, key, value, current_value);
            }

            const is_berlin = evm.hardfork.isAtLeast(.BERLIN);
            const access_cost = try evm.accessStorageSlot(frame.address, key);
            const original_value = originalValue(frame, evm, key, current_value, value);
            const gas_cost = if (is_istanbul)
                GasConstants.sstoreGasCostWithHardfork(
                    current_value,
                    original_value,
                    value,
                    access_cost == GasConstants.ColdSloadCost,
                    is_berlin,
                    true,
                )
            else if (current_value == 0 and value != 0)
                GasConstants.SstoreSetGas
            else
                GasConstants.SstoreResetGas;

            try charge(frame, gas_cost);

            if (is_istanbul) {
                if (current_value != value) {
                    const clear_refund: u64 = if (evm.hardfork.isAtLeast(.LONDON))
                        GasConstants.SstoreRefundGas // 4,800 (EIP-3529)
                    else
                        15000; // EIP-2200
                    if (original_value != 0 and current_value != 0 and value == 0) {
                        evm.add_refund(clear_refund);
                    }
                    if (original_value != 0 and current_value == 0) {
                        subRefund(evm, clear_refund);
                    }
                    if (original_value == value) {
                        const restore_refund: u64 = if (original_value == 0)
                            (if (is_berlin) 19900 else 19200)
                        else
                            (if (is_berlin) 2800 else 4200);
                        evm.add_refund(restore_refund);
                    }
                }
            } else if (current_value != 0 and value == 0) {
                evm.add_refund(15000);
            }

            try store(frame, evm, key, current_value, value);
            frame.pc += 1;
        }

        /// TLOAD opcode (0x5c) - Load word from transient storage (EIP-1153)
        pub fn tload(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-1153: TLOAD was introduced in Cancun hardfork
            if (evm.hardfork.isBefore(.CANCUN)) return error.InvalidOpcode;

            try charge(frame, GasConstants.TLoadGas);
            const key = try frame.popStack();
            const value = if (EvmcFrame.get(evm)) |external|
                external.getTransient(frame.address, key)
            else
                evm.storage.get_transient(frame.address, key);
            try frame.pushStack(value);
            if (evm.inspector) |sink| {
                @branchHint(.unlikely);
                sink.onTransientStorageChange(.{
                    .frame_id = frame.frame_id,
                    .address = frame.address,
                    .slot = key,
                    .value = value,
                    .is_write = false,
                });
            }
            frame.pc += 1;
        }

        /// TSTORE opcode (0x5d) - Save word to transient storage (EIP-1153)
        pub fn tstore(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-1153: TSTORE was introduced in Cancun hardfork
            if (evm.hardfork.isBefore(.CANCUN)) return error.InvalidOpcode;

            // EIP-1153: TSTORE cannot modify state in static call context
            if (frame.is_static) return error.StaticCallViolation;

            try charge(frame, GasConstants.TStoreGas);
            const key = try frame.popStack();
            const value = try frame.popStack();
            if (EvmcFrame.get(evm)) |external| {
                external.setTransient(frame.address, key, value);
            } else {
                try evm.storage.set_transient(frame.address, key, value);
            }
            if (evm.inspector) |sink| {
                @branchHint(.unlikely);
                sink.onTransientStorageChange(.{
                    .frame_id = frame.frame_id,
                    .address = frame.address,
                    .slot = key,
                    .value = value,
                    .is_write = true,
                });
            }
            frame.pc += 1;
        }
    };
}

test "unwritten SLOAD key at the word maximum returns zero" {
    var helper = try @import("test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.withBytecode(&.{0x54});
    try helper.frame.pushStack(std.math.maxInt(u256));
    try helper.frame.executeOpcode(0x54);
    try helper.assertStackTop(0);
    try std.testing.expectEqual(@as(usize, 1), helper.frame.pc);
}
