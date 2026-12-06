/// Storage opcode handlers for the EVM
const std = @import("std");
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
        /// SLOAD opcode (0x54) - Load word from storage
        pub fn sload(frame: *FrameType) FrameType.EvmError!void {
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
        fn sstoreAmsterdam(
            frame: *FrameType,
            evm: anytype,
            key: u256,
            value: u256,
            current_value: u256,
        ) FrameType.EvmError!void {
            const schedule = hardfork_hooks.GasSchedule.forFork(evm.hardfork);
            const original_value = evm.storage.get_original(frame.address, key);
            const access_cost = try evm.accessStorageSlot(frame.address, key);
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

            try evm.storage.set(frame.address, key, value);
            try evm.observeStorage(frame, key, current_value, value, false);
            frame.pc += 1;
        }

        /// SSTORE opcode (0x55) - Save word to storage
        pub fn sstore(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-214: SSTORE cannot modify state in static call context
            if (frame.is_static) return error.StaticCallViolation;

            if (frame.stack.items.len < 2) return error.StackUnderflow;

            // EIP-2200 (Istanbul+): SSTORE requires more than GAS_CALL_STIPEND (2300) gas.
            // Checked before any async slot request: the halt needs no storage data.
            // An exceptional halt burns all remaining gas.
            // EIP-8037: checks regular gas_remaining only (excludes state_gas_reservoir).
            if (evm.hardfork.isAtLeast(.ISTANBUL)) {
                if (frame.gas_remaining <= GasConstants.SstoreSentryGas) {
                    // Charging one gas past the stipend records the attempted cost for
                    // tracers and zeroes the remaining gas.
                    if (config.charge_gas) return frame.consumeGas(GasConstants.SstoreSentryGas + 1);
                    frame.gas_remaining = 0;
                    return error.OutOfGas;
                }
            }

            try ensureTopSlotLoaded(frame, evm, 2);

            const key = try frame.popStack();
            const value = try frame.popStack();

            // Get current value for gas calculation
            const current_value = try evm.storage.get(frame.address, key);

            if (hardfork_hooks.supportsAmsterdam(evm.hardfork)) {
                return sstoreAmsterdam(frame, evm, key, value, current_value);
            }

            // Calculate gas cost based on hardfork
            const gas_cost = if (evm.hardfork.isAtLeast(.ISTANBUL)) blk: {
                // EIP-2200 (Istanbul+): Complex storage gas metering with dirty tracking
                const original_value = evm.storage.get_original(frame.address, key);

                // EIP-2929 (Berlin+): Check if storage slot is cold and warm it
                const access_cost = try evm.accessStorageSlot(frame.address, key);
                const is_cold = access_cost == GasConstants.ColdSloadCost;

                // Use EIP-2200/EIP-3529 logic with hardfork-aware gas costs
                const is_berlin_or_later = evm.hardfork.isAtLeast(.BERLIN);
                const is_istanbul_or_later = evm.hardfork.isAtLeast(.ISTANBUL);
                break :blk GasConstants.sstoreGasCostWithHardfork(
                    current_value,
                    original_value,
                    value,
                    is_cold,
                    is_berlin_or_later,
                    is_istanbul_or_later,
                );
            } else blk: {
                _ = try evm.accessStorageSlot(frame.address, key);
                // Pre-Istanbul (Constantinople, Petersburg): Simple storage gas rules
                // If setting zero to non-zero: 20,000 gas
                // Otherwise: 5,000 gas
                break :blk if (current_value == 0 and value != 0)
                    GasConstants.SstoreSetGas // 20,000
                else
                    GasConstants.SstoreResetGas; // 5,000
            };

            try charge(frame, gas_cost);

            // Refund logic (hardfork-dependent)
            if (evm.hardfork.isAtLeast(.ISTANBUL) and evm.hardfork.isBefore(.LONDON)) {
                // EIP-2200 (Istanbul-London): Complex net gas metering refund logic
                const original_value = evm.storage.get_original(frame.address, key);

                if (current_value != value) {
                    // Case 1: Clearing storage for the first time in the transaction
                    if (original_value != 0 and current_value != 0 and value == 0) {
                        evm.add_refund(15000); // GAS_STORAGE_CLEAR_REFUND
                    }

                    // Case 2: Reversing a previous clear (was cleared earlier, now non-zero)
                    if (original_value != 0 and current_value == 0) {
                        // Subtract the refund that was given earlier
                        subRefund(evm, 15000);
                    }

                    // Case 3: Restoring to original value. The refunded amount differs between
                    // Istanbul (GAS_SLOAD=800) and Berlin (EIP-2929: warm=100, cold=2100).
                    if (original_value == value) {
                        if (original_value == 0) {
                            // Originally empty, SET earlier (20000), now restored to 0.
                            if (evm.hardfork.isAtLeast(.BERLIN)) {
                                evm.add_refund(20000 - 100); // GAS_STORAGE_SET - GAS_WARM_ACCESS = 19900
                            } else {
                                evm.add_refund(20000 - 800); // GAS_STORAGE_SET - GAS_SLOAD = 19200 (Istanbul)
                            }
                        } else {
                            // Originally non-empty, UPDATED earlier (5000), now restored.
                            if (evm.hardfork.isAtLeast(.BERLIN)) {
                                evm.add_refund(5000 - 2100 - 100); // UPDATE - COLD_SLOAD - WARM = 2800
                            } else {
                                evm.add_refund(5000 - 800); // GAS_STORAGE_UPDATE - GAS_SLOAD = 4200 (Istanbul)
                            }
                        }
                    }
                }
            } else if (evm.hardfork.isAtLeast(.LONDON)) {
                // EIP-3529 (London+): Refund logic matching Python cancun/vm/instructions/storage.py lines 106-124
                // IMPORTANT: All three refund cases are independent checks (not else-if), matching Python
                const original_value = evm.storage.get_original(frame.address, key);

                // Refund Counter Calculation (only when value changes)
                if (current_value != value) {
                    // Case 1: Clearing storage for the first time in the transaction (line 107-109)
                    if (original_value != 0 and current_value != 0 and value == 0) {
                        evm.add_refund(GasConstants.SstoreRefundGas); // 4,800 (GAS_STORAGE_CLEAR_REFUND)
                    }

                    // Case 2: Reversing a previous clear (line 111-113)
                    // This is a separate independent check, not else-if
                    if (original_value != 0 and current_value == 0) {
                        // Subtract the refund that was given earlier
                        subRefund(evm, GasConstants.SstoreRefundGas);
                    }

                    // Case 3: Restoring to original value (line 115-124)
                    // This is also a separate independent check, not else-if
                    if (original_value == value) {
                        if (original_value == 0) {
                            // Slot was originally empty and was SET earlier (cost 20000)
                            // Now restored to 0, refund: 20000 - 100 = 19900
                            evm.add_refund(GasConstants.SstoreSetGas - GasConstants.WarmStorageReadCost);
                        } else {
                            // Slot was originally non-empty and was UPDATED earlier
                            // Now restored to original, refund: 5000 - 2100 - 100 = 2800
                            evm.add_refund(GasConstants.SstoreResetGas - GasConstants.ColdSloadCost - GasConstants.WarmStorageReadCost);
                        }
                    }
                }
            } else {
                // Pre-Istanbul (Frontier-Constantinople-Petersburg): Simple clear refund
                if (current_value != 0 and value == 0) {
                    evm.add_refund(15000); // GAS_STORAGE_CLEAR_REFUND
                }
            }

            try evm.storage.set(frame.address, key, value);
            try evm.observeStorage(frame, key, current_value, value, false);
            frame.pc += 1;
        }

        /// TLOAD opcode (0x5c) - Load word from transient storage (EIP-1153)
        pub fn tload(frame: *FrameType) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-1153: TLOAD was introduced in Cancun hardfork
            if (evm.hardfork.isBefore(.CANCUN)) return error.InvalidOpcode;

            try charge(frame, GasConstants.TLoadGas);
            const key = try frame.popStack();
            const value = evm.storage.get_transient(frame.address, key);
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
            try evm.storage.set_transient(frame.address, key, value);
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
