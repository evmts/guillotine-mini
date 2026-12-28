/// System opcode handlers for the EVM (CALL, CREATE, SELFDESTRUCT)
const std = @import("std");
const EvmcFrame = @import("../evmc_frame.zig");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const Address = primitives.Address.Address;
const precompiles = @import("precompiles");
const hardfork_hooks = @import("../hardfork_hooks.zig");
const call_phase = @import("../evm_config.zig").call_phase;

/// Handlers struct - provides system operation handlers for a Frame type
/// The FrameType must have methods: getEvm, consumeGas, popStack, pushStack,
/// memoryRange, memoryRangeCost, expandMemory, readMemoryAlloc, writeMemorySlice
/// and fields appropriate for system operations
pub fn Handlers(FrameType: type) type {
    return HandlersWithConfig(FrameType, .{});
}

/// `Handlers` with comptime `HandlerConfig`. `.charge_gas = false` removes every
/// `consumeGas` call so callers can meter gas themselves.
pub fn HandlersWithConfig(FrameType: type, comptime config: HandlerConfig) type {
    const CallParams = FrameType.EvmType.CallParams;
    const CallResult = FrameType.EvmType.CallResult;
    const CreateResult = FrameType.EvmType.CreateResult;

    return struct {
        inline fn charge(frame: *FrameType, amount: u64) FrameType.EvmError!void {
            if (config.charge_gas) try frame.consumeGas(amount);
        }

        const CallKind = enum { call, callcode, delegatecall, staticcall };

        /// Base CALL-family cost before EIP-2929 (Berlin) replaced it with access costs.
        inline fn preBerlinCallGas(hardfork: primitives.Hardfork) u64 {
            return if (hardfork.isBefore(.TANGERINE_WHISTLE))
                GasConstants.CallBaseCost
            else
                GasConstants.CallCodeCost;
        }

        /// Low 160 bits of a stack word as an address.
        fn addressFromWord(word: u256) Address {
            var bytes: [20]u8 = undefined;
            var i: usize = 0;
            while (i < 20) : (i += 1) {
                bytes[19 - i] = @truncate(word >> @intCast(i * 8));
            }
            return Address{ .bytes = bytes };
        }

        fn addressToWord(address: Address) u256 {
            var val: u256 = 0;
            for (address.bytes) |b| val = (val << 8) | b;
            return val;
        }

        /// EIP-161 "alive": the account has a balance, code, or a nonce.
        ///
        /// Reads go through the miss-aware `Evm` getters. In an async transaction a field the
        /// host has not supplied yet is `error.NeedAsyncData`, never a guessed zero: a wrong
        /// guess changes the 25,000 new-account charge.
        fn accountIsAlive(evm: anytype, address: Address) error{NeedAsyncData}!bool {
            const alive = evm.get_balance(address) > 0 or
                evm.get_raw_code(address).len > 0 or
                evm.getNonce(address) > 0;
            if (asyncPending(evm)) return error.NeedAsyncData;
            return alive;
        }

        /// True when a miss-aware `Evm` getter has requested host data the async
        /// transaction has not supplied yet. Evm types without async support never suspend.
        inline fn asyncPending(evm: anytype) bool {
            if (comptime @hasField(@TypeOf(evm.*), "async_restart_pending")) return evm.async_restart_pending;
            return false;
        }

        /// Shared CREATE / CREATE2 implementation. Split like `callCommon`, so a nested
        /// creation keeps only this small function on the native stack.
        noinline fn createCommon(frame: *FrameType, is_create2: bool) FrameType.EvmError!void {
            const evm = frame.getEvm();
            const frame_allocator = frame.allocator;
            var pending: PendingCreate = undefined;
            try prepareCreate(frame, is_create2, &pending);
            defer if (pending.init_code_buf) |buf| frame_allocator.free(buf);
            const result = try evm.inner_create(pending.value, pending.init_code, pending.gas, pending.salt);
            // Nested execution may move frames; re-fetch the active frame.
            return finishCreate(evm.getCurrentFrame() orelse frame, &pending, &result);
        }

        const PendingCreate = struct {
            value: u256,
            salt: ?u256,
            init_code: []const u8,
            /// Owned copy of the init code when parent memory cannot back it.
            init_code_buf: ?[]u8,
            gas: u64,
            state_gas: u64,
        };

        fn prepareCreate(frame: *FrameType, is_create2: bool, pending: *PendingCreate) callconv(call_phase) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-1014: CREATE2 opcode was introduced in Constantinople hardfork
            if (is_create2 and evm.hardfork.isBefore(.CONSTANTINOPLE)) return error.InvalidOpcode;

            // EIP-214: CREATE/CREATE2 cannot be executed in static call context
            if (frame.is_static) return error.StaticCallViolation;

            // Clear return_data at the start (per Python reference implementation)
            frame.return_data = &[_]u8{};

            const value = try frame.popStack();
            const offset = try frame.popStack();
            const length = try frame.popStack();
            const salt: u256 = if (is_create2) try frame.popStack() else 0;

            // EIP-3860 (Shanghai+) / EIP-7954 (Amsterdam+): reject oversize initcode before
            // expanding or copying memory. Exceptional halt: all gas is consumed.
            const max_initcode = hardfork_hooks.maxInitcodeSize(evm.hardfork, GasConstants.MaxInitcodeSize);
            if (evm.hardfork.isAtLeast(.SHANGHAI) and length > max_initcode) {
                frame.gas_remaining = 0;
                return error.OutOfGas;
            }

            // A zero-length init code never touches memory, whatever its offset.
            const range = try frame.memoryRange(offset, length);
            const len: u32 = if (range) |r| r.len else 0;
            const base_cost = if (is_create2) frame.create2GasCost(len) else frame.createGasCost(len);
            try charge(frame, base_cost +| frame.memoryRangeCost(range));

            // Read init code from memory (zero-copy when backed by parent memory).
            var init_code: []const u8 = &.{};
            var init_code_buf: ?[]u8 = null;
            errdefer if (init_code_buf) |buf| frame.allocator.free(buf);
            if (range) |r| {
                try frame.expandMemory(r.end);
                if (r.end <= frame.memory.items.len) {
                    init_code = frame.memory.items[r.offset..@intCast(r.end)];
                } else {
                    const code = try frame.readMemoryAlloc(frame.allocator, r);
                    init_code_buf = code;
                    init_code = code;
                }
            }

            // EIP-8037 (Amsterdam+): charge account-creation state gas (183,600) after
            // pre-flight balance/nonce/depth checks and before 63/64 forwarding, only when
            // the target address is not already alive. Refunded to reservoir on failure.
            var create_state_gas: u64 = 0;
            if (hardfork_hooks.supportsAmsterdam(evm.hardfork)) {
                const sender_nonce = evm.getNonce(frame.address);
                const has_balance = value == 0 or evm.get_balance(frame.address) >= value;
                if (asyncPending(evm)) return error.NeedAsyncData;
                const preflight_ok = has_balance and
                    sender_nonce < std.math.maxInt(u64) and
                    evm.canPushFrame();
                if (preflight_ok) {
                    const dest_addr = if (is_create2)
                        try evm.computeCreate2Address(frame.address, salt, init_code)
                    else
                        try evm.computeCreateAddress(frame.address, sender_nonce);
                    if (!(try accountIsAlive(evm, dest_addr))) {
                        create_state_gas = hardfork_hooks.GasSchedule.forFork(evm.hardfork).create.state;
                        if (config.charge_gas) try frame.chargeStateGas(create_state_gas);
                    }
                }
            }

            // Calculate available gas
            const remaining_gas = @as(u64, @intCast(@max(frame.gas_remaining, 0)));
            // EIP-150: all but 1/64th (introduced in Tangerine Whistle)
            // Before EIP-150: forward all remaining gas
            const max_gas = if (evm.hardfork.isAtLeast(.TANGERINE_WHISTLE))
                remaining_gas - (remaining_gas / 64)
            else
                remaining_gas;

            pending.* = .{
                .value = value,
                .salt = if (is_create2) salt else null,
                .init_code = init_code,
                .init_code_buf = init_code_buf,
                .gas = max_gas,
                .state_gas = create_state_gas,
            };
        }

        fn finishCreate(active_frame: *FrameType, pending: *const PendingCreate, result: *const CreateResult) callconv(call_phase) FrameType.EvmError!void {
            if (config.charge_gas and pending.state_gas > 0 and !result.success) {
                active_frame.refundStateGas(pending.state_gas);
            }

            // Update gas
            const gas_used = pending.gas -| result.gas_left;
            if (active_frame.step_metering) active_frame.step_child_gas_spent = gas_used;
            // Safely cast gas_used - if it exceeds i64::MAX, clamp gas_remaining to 0
            const gas_used_i64 = std.math.cast(i64, gas_used) orelse {
                active_frame.gas_remaining = 0;
                return error.OutOfGas;
            };
            active_frame.gas_remaining -= gas_used_i64;

            // Set return_data according to CREATE semantics:
            // - On success: return_data is empty
            // - On failure: return_data is the child's output
            active_frame.return_data = if (result.success) &[_]u8{} else result.output;

            // Push address onto stack (0 if failed)
            try active_frame.pushStack(if (result.success) addressToWord(result.address) else 0);

            active_frame.pc += 1;
        }

        /// Shared CALL / CALLCODE / DELEGATECALL / STATICCALL implementation.
        ///
        /// Mirrors execution-specs `system.py`: compute memory expansion and extra gas,
        /// derive the forwarded gas, charge everything at once, then expand memory.
        ///
        /// Runs the child from a small native stack frame. `prepareCall` and `finishCall`
        /// return before and after it, so their locals are not multiplied by the call depth.
        noinline fn callCommon(frame: *FrameType, kind: CallKind) FrameType.EvmError!void {
            const evm = frame.getEvm();
            const frame_allocator = frame.allocator;
            var pending: PendingCall = undefined;
            try prepareCall(frame, kind, &pending);
            defer if (pending.input_buf) |buf| frame_allocator.free(buf);
            const result = evm.inner_call(pending.params);
            return finishCall(evm, &pending, &result);
        }

        const PendingCall = struct {
            params: CallParams,
            /// Owned copy of the input when parent memory cannot back it.
            input_buf: ?[]u8,
            out_offset: u32,
            out_len: u32,
            available_gas: u64,
            new_account_state_gas: u64,
        };

        fn prepareCall(frame: *FrameType, kind: CallKind, pending: *PendingCall) callconv(call_phase) FrameType.EvmError!void {
            const evm = frame.getEvm();

            // EIP-7: DELEGATECALL was introduced in Homestead hardfork
            if (kind == .delegatecall and evm.hardfork.isBefore(.HOMESTEAD)) return error.InvalidOpcode;
            // EIP-214: STATICCALL was introduced in Byzantium hardfork
            if (kind == .staticcall and evm.hardfork.isBefore(.BYZANTIUM)) return error.InvalidOpcode;

            const has_value_arg = kind == .call or kind == .callcode;
            const gas = try frame.popStack();
            const address_u256 = try frame.popStack();
            const value_arg: u256 = if (has_value_arg) try frame.popStack() else 0;
            const in_offset = try frame.popStack();
            const in_length = try frame.popStack();
            const out_offset = try frame.popStack();
            const out_length = try frame.popStack();

            // EIP-214: CALL with non-zero value cannot be executed in static call context
            if (kind == .call and frame.is_static and value_arg > 0) return error.StaticCallViolation;

            const call_address = addressFromWord(address_u256);

            // Memory regions. Zero-length regions ignore their offsets entirely; a
            // non-empty region past the u32 memory model is unaffordable (OutOfGas).
            const in_range = try frame.memoryRange(in_offset, in_length);
            const out_range = try frame.memoryRange(out_offset, out_length);
            const in_end: u64 = if (in_range) |r| r.end else 0;
            const out_end: u64 = if (out_range) |r| r.end else 0;
            const max_end = @max(in_end, out_end);
            // Both regions are charged together, so only the incremental expansion is paid.
            const mem_cost: u64 = if (max_end > 0) frame.memoryExpansionCost(max_end) else 0;

            // Extra gas: base cost (pre-Berlin), value transfer, new account, access costs.
            const schedule = hardfork_hooks.GasSchedule.forFork(evm.hardfork);
            const is_amsterdam = hardfork_hooks.supportsAmsterdam(evm.hardfork);
            var gas_cost: u64 = mem_cost;
            var new_account_state_gas: u64 = 0;
            if (evm.hardfork.isBefore(.BERLIN)) {
                gas_cost +|= preBerlinCallGas(evm.hardfork);
            }
            if (has_value_arg and value_arg > 0) {
                gas_cost +|= schedule.callValue();
            }
            if (kind == .call) {
                // Before EIP-161 (Spurious Dragon) any call to a non-existent account pays
                // the new-account charge. From Spurious Dragon only a value-bearing call to
                // a dead (empty) account pays it.
                const charge_new_account = if (evm.hardfork.isBefore(.SPURIOUS_DRAGON))
                    !evm.accountExists(call_address)
                else
                    value_arg > 0 and !(try accountIsAlive(evm, call_address));
                // `accountExists` reads balance and code through the miss-aware getters too.
                if (asyncPending(evm)) return error.NeedAsyncData;
                if (charge_new_account) {
                    if (is_amsterdam) {
                        new_account_state_gas = schedule.new_account.state;
                    } else {
                        gas_cost +|= GasConstants.CallNewAccountGas;
                    }
                }
            }

            // EIP-2929 (Berlin+) / EIP-8038 (Amsterdam+): access target account (warm/cold).
            // Returns 0 pre-Berlin, 100 warm, 2600 cold (3000 cold on Amsterdam).
            gas_cost +|= try evm.accessAddress(call_address);

            // EIP-7702 (Prague+): a delegated target also charges for accessing its delegate.
            if (comptime @hasDecl(@TypeOf(evm.*), "get_delegated_target")) {
                if (evm.get_delegated_target(call_address)) |delegate| {
                    gas_cost +|= try evm.accessAddress(delegate);
                }
            }

            // Forwarded gas.
            const gas_limit: u64 = std.math.cast(u64, gas) orelse std.math.maxInt(u64);
            const forwarded_gas: u64 = if (evm.hardfork.isBefore(.TANGERINE_WHISTLE)) blk: {
                // Before EIP-150 the requested gas is charged in full; asking for more
                // than remains is an out-of-gas halt, not a clamp.
                try charge(frame, gas_cost +| gas_limit);
                break :blk gas_limit;
            } else if (is_amsterdam) blk: {
                // EIP-8037: pre-charged regular and state gas reduce available gas before
                // computing the EIP-150 63/64 forwarding cap.
                try charge(frame, gas_cost);
                if (config.charge_gas and new_account_state_gas > 0) {
                    try frame.chargeStateGas(new_account_state_gas);
                }
                const remaining: u64 = @intCast(@max(frame.gas_remaining, 0));
                const max_gas = remaining - (remaining / 64);
                const forwarded = @min(gas_limit, max_gas);
                try charge(frame, forwarded);
                break :blk forwarded;
            } else blk: {
                // EIP-150: forward at most all but 1/64th of the gas left after extra costs.
                const remaining: u64 = @intCast(@max(frame.gas_remaining, 0));
                const after_charge = remaining -| gas_cost;
                const max_gas = after_charge - (after_charge / 64);
                const forwarded = @min(gas_limit, max_gas);
                try charge(frame, gas_cost +| forwarded);
                break :blk forwarded;
            };

            // The stipend is free to the caller.
            const available_gas: u64 = if (has_value_arg and value_arg > 0)
                forwarded_gas +| GasConstants.CallStipend
            else
                forwarded_gas;

            // Memory grows only once the charge has succeeded.
            try frame.expandMemory(max_end);

            // Read input data from memory (zero-copy when backed by parent memory).
            var input_data: []const u8 = &.{};
            var input_data_buf: ?[]u8 = null;
            if (in_range) |r| {
                if (r.end <= frame.memory.items.len and evm.precompile_overrides.len == 0) {
                    input_data = frame.memory.items[r.offset..@intCast(r.end)];
                } else {
                    const data = try frame.readMemoryAlloc(frame.allocator, r);
                    input_data_buf = data;
                    input_data = data;
                }
            }

            pending.* = .{
                .params = undefined,
                .input_buf = input_data_buf,
                .out_offset = if (out_range) |r| r.offset else 0,
                .out_len = if (out_range) |r| r.len else 0,
                .available_gas = available_gas,
                .new_account_state_gas = new_account_state_gas,
            };
            pending.params = switch (kind) {
                .call => CallParams{ .call = .{
                    .caller = frame.address,
                    .to = call_address,
                    .value = value_arg,
                    .input = input_data,
                    .gas = available_gas,
                } },
                .callcode => CallParams{ .callcode = .{
                    .caller = frame.address,
                    .to = call_address,
                    .value = value_arg,
                    .input = input_data,
                    .gas = available_gas,
                } },
                // EIP-7: DELEGATECALL keeps the parent's caller and call value.
                .delegatecall => CallParams{ .delegatecall = .{
                    .caller = frame.caller,
                    .to = call_address,
                    .input = input_data,
                    .gas = available_gas,
                    .value = frame.value,
                } },
                .staticcall => CallParams{ .staticcall = .{
                    .caller = frame.address,
                    .to = call_address,
                    .input = input_data,
                    .gas = available_gas,
                } },
            };
        }

        fn finishCall(evm: *FrameType.EvmType, pending: *const PendingCall, result: *const CallResult) callconv(call_phase) FrameType.EvmError!void {
            // Nested execution may move frames; re-fetch the active frame.
            const active_frame = evm.getCurrentFrame() orelse return error.MemoryError;
            if (config.charge_gas and pending.new_account_state_gas > 0 and !result.success) {
                active_frame.refundStateGas(pending.new_account_state_gas);
            }

            // Write output to memory (expansion was charged upfront). Only the bytes the
            // child returned are written; the rest of the output region is untouched.
            if (pending.out_len > 0) {
                const copy_len = @min(@as(usize, pending.out_len), result.output.len);
                try active_frame.writeMemorySlice(pending.out_offset, result.output[0..copy_len]);
            }

            active_frame.return_data = result.output;
            try active_frame.pushStack(if (result.success) 1 else 0);

            // Refund unused gas (including any unused stipend).
            // Per Python: evm.gas_left += child_evm.gas_left
            const gas_to_refund = @min(result.gas_left, pending.available_gas);
            if (active_frame.step_metering) active_frame.step_child_gas_spent = pending.available_gas - gas_to_refund;
            const gas_to_refund_i64 = std.math.cast(i64, gas_to_refund) orelse std.math.maxInt(i64);
            active_frame.gas_remaining = active_frame.gas_remaining +| gas_to_refund_i64;

            active_frame.pc += 1;
        }
        /// CREATE opcode (0xf0) - Create a new contract
        pub fn create(frame: *FrameType) FrameType.EvmError!void {
            return createCommon(frame, false);
        }

        /// CALL opcode (0xf1) - Message call into an account
        pub fn call(frame: *FrameType) FrameType.EvmError!void {
            return callCommon(frame, .call);
        }

        /// CALLCODE opcode (0xf2) - Message call into this account with another account's code
        pub fn callcode(frame: *FrameType) FrameType.EvmError!void {
            return callCommon(frame, .callcode);
        }

        /// DELEGATECALL opcode (0xf4) - Message call with another account's code, but keep current msg.sender and msg.value
        pub fn delegatecall(frame: *FrameType) FrameType.EvmError!void {
            return callCommon(frame, .delegatecall);
        }

        /// STATICCALL opcode (0xfa) - Static message call (no state modifications allowed)
        pub fn staticcall(frame: *FrameType) FrameType.EvmError!void {
            return callCommon(frame, .staticcall);
        }

        /// CREATE2 opcode (0xf5) - Create a new contract with deterministic address
        pub fn create2(frame: *FrameType) FrameType.EvmError!void {
            return createCommon(frame, true);
        }

        /// SELFDESTRUCT opcode (0xff) - Halt execution and register account for deletion
        pub fn selfdestruct(frame: *FrameType) FrameType.EvmError!void {
            const beneficiary_u256 = try frame.popStack();
            const beneficiary = addressFromWord(beneficiary_u256);

            const evm_ptr = frame.getEvm();
            const schedule = hardfork_hooks.GasSchedule.forFork(frame.hardfork);
            const is_amsterdam = hardfork_hooks.supportsAmsterdam(frame.hardfork);

            // Base: 0 before Tangerine Whistle, 5000 after (EIP-150).
            var gas_cost = frame.selfdestructGasCost();

            // EIP-2929 (Berlin+) / EIP-8038 (Amsterdam+): Check if beneficiary is cold.
            // SELFDESTRUCT only adds the access cost when the beneficiary is cold.
            const access_cost = try evm_ptr.accessAddress(beneficiary);
            if (access_cost == schedule.cold_account_access) gas_cost += access_cost;

            // Miss-aware reads: an async transaction fetches both balances before pricing or
            // moving value, so an unfetched beneficiary balance is never overwritten.
            const self_balance = evm_ptr.get_balance(frame.address);
            const beneficiary_balance_before = evm_ptr.get_balance(beneficiary);
            if (asyncPending(evm_ptr)) return error.NeedAsyncData;

            // New-beneficiary surcharge by fork:
            // - before Tangerine Whistle: none
            // - Tangerine Whistle (EIP-150): beneficiary does not exist in the state trie
            // - Spurious Dragon..Osaka (EIP-161): dead beneficiary + self_balance > 0 => 25,000 regular
            // - Amsterdam+ (EIP-8038/EIP-8037): dead beneficiary + self_balance > 0 => 9,000 regular + 183,600 state
            var new_beneficiary_state_gas: u64 = 0;
            if (frame.hardfork.isAtLeast(.SPURIOUS_DRAGON)) {
                if (self_balance > 0 and !(try accountIsAlive(evm_ptr, beneficiary))) {
                    if (is_amsterdam) {
                        gas_cost += schedule.account_write;
                        new_beneficiary_state_gas = schedule.new_account.state;
                    } else {
                        gas_cost += GasConstants.CallNewAccountGas;
                    }
                }
            } else if (frame.hardfork.isAtLeast(.TANGERINE_WHISTLE)) {
                const exists = evm_ptr.accountExists(beneficiary);
                if (asyncPending(evm_ptr)) return error.NeedAsyncData;
                if (!exists) gas_cost += GasConstants.CallNewAccountGas;
            }

            try charge(frame, gas_cost);
            if (config.charge_gas and new_beneficiary_state_gas > 0) {
                try frame.chargeStateGas(new_beneficiary_state_gas);
            }

            // EIP-214: SELFDESTRUCT cannot be executed in static call context
            // This check must happen AFTER gas charging (Python reference line 525)
            if (frame.is_static) return error.StaticCallViolation;

            if (EvmcFrame.get(evm_ptr)) |external| {
                // The client owns both balances and knows whether the account was
                // created in this transaction. It also tracks pre-London refunds.
                if (external.selfDestruct(frame.address, beneficiary)) evm_ptr.add_refund(frame.selfdestructRefund());
                frame.stopped = true;
                return;
            }

            // EIP-161: SELFDESTRUCT touches the beneficiary, so an existing empty
            // beneficiary is deleted at transaction end even for a 0-wei transfer.
            try evm_ptr.touchAccount(beneficiary);

            // Transfer balance from originator to beneficiary
            // Pre-Cancun vs Cancun+ have different balance transfer semantics
            if (frame.hardfork.isAtLeast(.CANCUN)) {
                // EIP-6780 (Cancun+): move_ether semantics. When sender == recipient the
                // balance is decreased then increased, so it stays the same.
                try evm_ptr.setBalanceWithSnapshot(frame.address, 0);

                // Read beneficiary balance AFTER zeroing the originator (sender == recipient case)
                const beneficiary_balance = evm_ptr.get_balance(beneficiary);
                try evm_ptr.setBalanceWithSnapshot(beneficiary, beneficiary_balance + self_balance);
            } else {
                // Pre-Cancun: read beneficiary balance BEFORE modifying anything so a
                // self-beneficiary ends with zero balance.
                try evm_ptr.setBalanceWithSnapshot(beneficiary, beneficiary_balance_before + self_balance);
                try evm_ptr.setBalanceWithSnapshot(frame.address, 0);
            }

            // EIP-7708 (Amsterdam+): emit system Transfer log on nonzero non-self transfer.
            if (hardfork_hooks.supportsEthTransferLogs(frame.hardfork)) {
                try evm_ptr.emitEthTransferLog(frame.address, beneficiary, self_balance);
            }

            // The pre-London selfdestruct refund (24000) is granted at most once per account
            // per transaction: only when it is not already marked for deletion.
            const already_marked_for_deletion = evm_ptr.selfdestructed_accounts.contains(frame.address);

            // EIP-6780 (Cancun+): Only delete if created in same transaction
            // EIP-8246 (Amsterdam+): Do not burn self-beneficiary balance.
            // Pre-Cancun: Always delete the account
            if (frame.hardfork.isAtLeast(.CANCUN)) {
                if (evm_ptr.created_accounts.contains(frame.address)) {
                    // Mark for deletion - actual deletion at end of transaction
                    if (comptime @hasDecl(@TypeOf(evm_ptr.*), "markSelfDestructed")) {
                        try evm_ptr.markSelfDestructed(frame.address);
                    } else {
                        try evm_ptr.selfdestructed_accounts.put(frame.address, {});
                    }
                    // EIP-6780 (Cancun..Osaka): burn balance unconditionally (self-beneficiary case).
                    if (!is_amsterdam) {
                        try evm_ptr.setBalanceWithSnapshot(frame.address, 0);
                    }
                }
                // If not created in same tx: balance transferred but code/storage/nonce persist
            } else {
                if (comptime @hasDecl(@TypeOf(evm_ptr.*), "markSelfDestructed")) {
                    try evm_ptr.markSelfDestructed(frame.address);
                } else {
                    try evm_ptr.selfdestructed_accounts.put(frame.address, {});
                }
            }

            // Apply refund to EVM's gas_refund counter (at most once per account per tx).
            const refund = frame.selfdestructRefund();
            if (refund > 0 and !already_marked_for_deletion) {
                evm_ptr.add_refund(refund);
            }

            if (evm_ptr.inspector) |sink| {
                @branchHint(.unlikely);
                sink.onSelfDestruct(.{
                    .frame_id = frame.frame_id,
                    .address = frame.address,
                    .beneficiary = beneficiary,
                    .value = self_balance,
                });
            }
            frame.stopped = true;
        }
    };
}

test "SELFDESTRUCT rejects static execution before modifying state" {
    var helper = try @import("test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.withBytecode(&.{0xff});
    helper.withStaticCall(true);
    try helper.frame.pushStack(17);
    try std.testing.expectError(error.StaticCallViolation, helper.frame.executeOpcode(0xff));
    try std.testing.expectEqual(@as(usize, 0), helper.frame.pc);
}
