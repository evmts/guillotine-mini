//! Whole-transaction state transitions checked against published EIP vectors and
//! fork rules, never against this repository's own gas constants.
const std = @import("std");
const evm = @import("evm");
const primitives = @import("voltaire");
const Address = primitives.Address;
const Evm = evm.Evm(.{});
const SteppingEvm = evm.Evm(.{ .enable_compiled_interpreter = false });
const Fork = evm.Hardfork;
const t = std.testing;

const origin = Address.fromU256(0xcafe_0001);
const driver = Address.fromU256(0xcafe_0002);
const target = Address.fromU256(0xcafe_0003);
const neighbour = Address.fromU256(0xcafe_0004);
const beneficiary = Address.fromU256(0xcafe_0005);
const committing = Address.fromU256(0xcafe_0006);
const reverting = Address.fromU256(0xcafe_0007);

const tx_gas = 1_000_000;

/// The compiled interpreter inlines its own SLOAD and SSTORE, the uncompiled loop
/// inlines SLOAD, and a traced transaction uses the opcode handlers. The choice of
/// engine must never change gas, refunds or state.
const Engine = enum { compiled, uncompiled, traced };

fn EngineVm(comptime engine: Engine) type {
    return if (engine == .uncompiled) SteppingEvm else Evm;
}

fn initVm(vm: anytype, fork: Fork) !void {
    try vm.init(t.allocator, null, fork, null, origin, 0, null);
}

fn transactWithGas(vm: anytype, to: Address, value: u256, input: []const u8, gas: u64) evm.CallResult {
    return vm.call(.{ .call = .{ .caller = origin, .to = to, .value = value, .input = input, .gas = gas } });
}

fn transact(vm: anytype, to: Address, value: u256, input: []const u8) evm.CallResult {
    return transactWithGas(vm, to, value, input, tx_gas);
}

fn wordAt(output: []const u8, index: usize) !u256 {
    if (output.len < (index + 1) * 32) return error.ShortOutput;
    return std.mem.readInt(u256, output[index * 32 ..][0..32], .big);
}

fn slotKey(address: Address, slot: u256) evm.StorageKey {
    return .{ .address = address.bytes, .slot = slot };
}

/// CALL(gas(), to, 0, 0, in_size, 0, 0), leaving the status on the stack.
fn callStep(comptime to: Address, comptime in_size: u8) [33]u8 {
    return [_]u8{ 0x60, 0, 0x60, 0, 0x60, in_size, 0x60, 0, 0x60, 0, 0x73 } ++ to.bytes ++ [_]u8{ 0x5a, 0xf1 };
}

// ---- SSTORE net metering ----------------------------------------------------------

const Vector = struct {
    original: u8,
    writes: []const u8,
    gas: u64,
    refund: u64,
};

/// EIP-2200 "Test Cases" (SLOAD_GAS = 800).
const eip_2200 = [_]Vector{
    .{ .original = 0, .writes = &.{ 0, 0 }, .gas = 1612, .refund = 0 },
    .{ .original = 0, .writes = &.{ 0, 1 }, .gas = 20812, .refund = 0 },
    .{ .original = 0, .writes = &.{ 1, 0 }, .gas = 20812, .refund = 19200 },
    .{ .original = 0, .writes = &.{ 1, 2 }, .gas = 20812, .refund = 0 },
    .{ .original = 0, .writes = &.{ 1, 1 }, .gas = 20812, .refund = 0 },
    .{ .original = 1, .writes = &.{ 0, 0 }, .gas = 5812, .refund = 15000 },
    .{ .original = 1, .writes = &.{ 0, 1 }, .gas = 5812, .refund = 4200 },
    .{ .original = 1, .writes = &.{ 0, 2 }, .gas = 5812, .refund = 0 },
    .{ .original = 1, .writes = &.{ 2, 0 }, .gas = 5812, .refund = 15000 },
    .{ .original = 1, .writes = &.{ 2, 3 }, .gas = 5812, .refund = 0 },
    .{ .original = 1, .writes = &.{ 2, 1 }, .gas = 5812, .refund = 4200 },
    .{ .original = 1, .writes = &.{ 2, 2 }, .gas = 5812, .refund = 0 },
    .{ .original = 1, .writes = &.{ 1, 0 }, .gas = 5812, .refund = 15000 },
    .{ .original = 1, .writes = &.{ 1, 2 }, .gas = 5812, .refund = 0 },
    .{ .original = 1, .writes = &.{ 1, 1 }, .gas = 1612, .refund = 0 },
    .{ .original = 0, .writes = &.{ 1, 0, 1 }, .gas = 40818, .refund = 19200 },
    .{ .original = 1, .writes = &.{ 0, 1, 0 }, .gas = 10818, .refund = 19200 },
};

/// EIP-3529 "With reduced refunds" (EIP-2929 costs, slot already warm).
const eip_3529 = [_]Vector{
    .{ .original = 0, .writes = &.{ 0, 0 }, .gas = 212, .refund = 0 },
    .{ .original = 0, .writes = &.{ 0, 1 }, .gas = 20112, .refund = 0 },
    .{ .original = 0, .writes = &.{ 1, 0 }, .gas = 20112, .refund = 19900 },
    .{ .original = 0, .writes = &.{ 1, 2 }, .gas = 20112, .refund = 0 },
    .{ .original = 0, .writes = &.{ 1, 1 }, .gas = 20112, .refund = 0 },
    .{ .original = 1, .writes = &.{ 0, 0 }, .gas = 3012, .refund = 4800 },
    .{ .original = 1, .writes = &.{ 0, 1 }, .gas = 3012, .refund = 2800 },
    .{ .original = 1, .writes = &.{ 0, 2 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .writes = &.{ 2, 0 }, .gas = 3012, .refund = 4800 },
    .{ .original = 1, .writes = &.{ 2, 3 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .writes = &.{ 2, 1 }, .gas = 3012, .refund = 2800 },
    .{ .original = 1, .writes = &.{ 2, 2 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .writes = &.{ 1, 0 }, .gas = 3012, .refund = 4800 },
    .{ .original = 1, .writes = &.{ 1, 2 }, .gas = 3012, .refund = 0 },
    .{ .original = 1, .writes = &.{ 1, 1 }, .gas = 212, .refund = 0 },
    .{ .original = 0, .writes = &.{ 1, 0, 1 }, .gas = 40118, .refund = 19900 },
    .{ .original = 1, .writes = &.{ 0, 1, 0 }, .gas = 5918, .refund = 7600 },
};

/// EIP-3529 "With current refunds": the Berlin table differs from London's only in
/// the refunds of the four sequences that clear a slot whose original value is 1.
const eip_2929 = blk: {
    var table = eip_3529;
    for ([_]usize{ 5, 8, 12 }) |i| table[i].refund = 15000;
    table[16].refund = 17800;
    break :blk table;
};

const Metering = struct { fork: Fork, vectors: []const Vector };
const metering = [_]Metering{
    .{ .fork = .ISTANBUL, .vectors = &eip_2200 },
    .{ .fork = .BERLIN, .vectors = &eip_2929 },
    .{ .fork = .LONDON, .vectors = &eip_3529 },
    .{ .fork = .OSAKA, .vectors = &eip_3529 },
};

const Budget = enum { ample, tight, short };

fn checkVector(comptime engine: Engine, fork: Fork, vector: Vector, cold: bool, budget: Budget) !void {
    var tracer = evm.Tracer.init(t.allocator);
    defer tracer.deinit();
    var vm: EngineVm(engine) = undefined;
    try initVm(&vm, fork);
    defer vm.deinit();
    if (engine == .traced) {
        tracer.enable();
        vm.setTracer(&tracer);
    }

    // PUSH1 value, PUSH1 0, SSTORE per write, exactly the bytecode in the EIPs.
    var code: [15]u8 = undefined;
    for (vector.writes, 0..) |value, n| code[n * 5 ..][0..5].* = .{ 0x60, value, 0x60, 0, 0x55 };
    try vm.code.put(target, code[0 .. vector.writes.len * 5]);
    if (vector.original != 0) try vm.storage.storage.put(slotKey(target, 0), vector.original);
    const slot_zero = [_][32]u8{@splat(0)};
    if (fork.isAtLeast(.BERLIN) and !cold)
        vm.setAccessList(&.{.{ .address = target, .storage_keys = &slot_zero }});

    // EIP-2929 adds COLD_SLOAD_COST once, on the first touch.
    const used = vector.gas + @as(u64, if (cold) 2100 else 0);
    const gas = switch (budget) {
        .ample => tx_gas,
        // The last SSTORE must start with more than the 2300 gas stipend (EIP-2200).
        .tight => used + 2300,
        .short => used - 1,
    };
    const result = transactWithGas(&vm, target, 0, &.{}, gas);
    if (budget == .short) {
        try t.expect(!result.success);
        try t.expectEqual(0, result.gas_left);
        try t.expectEqual(0, result.refund_counter);
        try t.expectEqual(vector.original, try vm.storage.get(target, 0));
        return;
    }
    try t.expect(result.success);
    try t.expectEqual(used, gas - result.gas_left);
    try t.expectEqual(vector.refund, result.refund_counter);
    try t.expectEqual(vector.writes[vector.writes.len - 1], try vm.storage.get(target, 0));
    // The traced run really went through the stepping path: three opcodes per write.
    if (engine == .traced) try t.expect(tracer.entries.items.len >= vector.writes.len * 3);
}

test "SSTORE sequences match the EIP-2200 and EIP-3529 gas and refund tables on every engine" {
    inline for (comptime std.enums.values(Engine)) |engine| {
        for (metering) |rules| for (rules.vectors, 0..) |vector, i| for ([_]bool{ false, true }) |cold| {
            if (cold and rules.fork.isBefore(.BERLIN)) continue;
            errdefer std.debug.print("{t} {t} vector {d}: {any}, cold {}\n", .{ engine, rules.fork, i, vector, cold });
            try checkVector(engine, rules.fork, vector, cold, .ample);
            try checkVector(engine, rules.fork, vector, cold, .tight);
            try checkVector(engine, rules.fork, vector, cold, .short);
        };
    }
}

test "SLOAD is cold again after the frame that warmed the slot reverts" {
    // GAS; SLOAD(0); POP; GAS; return or revert with the difference, picked by calldata[0].
    const meter = [_]u8{
        0x5a, 0x60, 0,    0x54, 0x50, 0x5a, 0x90, 0x03, 0x60, 0, 0x52,
        0x60, 0,    0x35, 0x60, 0x17, 0x57, 0x60, 0x20, 0x60, 0, 0xf3,
        0x00, 0x5b, 0x60, 0x20, 0x60, 0,    0xfd,
    };
    // Revert, commit, commit, copying each frame's 32 return bytes to its own word.
    const code = comptime blk: {
        var program: []const u8 = &.{};
        for ([_]u8{ 1, 0, 0 }, 0..) |reverts, n| {
            program = program ++ [_]u8{ 0x60, reverts, 0x60, 0, 0x52 } ++ callStep(target, 32) ++
                [_]u8{ 0x50, 0x60, 0x20, 0x60, 0, 0x60, 0x20 * (n + 1), 0x3e };
        }
        break :blk program ++ [_]u8{ 0x60, 0x60, 0x60, 0x20, 0xf3 };
    };
    // PUSH1 + POP + the closing GAS cost 7 on top of the SLOAD itself (EIP-2929).
    const cold = 2100 + 7;
    const warm = 100 + 7;

    inline for (comptime std.enums.values(Engine)) |engine| for ([_]Fork{ .BERLIN, .OSAKA }) |fork| {
        errdefer std.debug.print("{t} {t}\n", .{ engine, fork });
        var tracer = evm.Tracer.init(t.allocator);
        defer tracer.deinit();
        var vm: EngineVm(engine) = undefined;
        try initVm(&vm, fork);
        defer vm.deinit();
        if (engine == .traced) {
            tracer.enable();
            vm.setTracer(&tracer);
        }
        try vm.code.put(driver, code);
        try vm.code.put(target, &meter);
        // The access warmed by one transaction is cold in the next.
        for (0..2) |_| {
            const result = transact(&vm, driver, 0, &.{});
            try t.expect(result.success);
            for ([_]u256{ cold, cold, warm }, 0..) |expected, n|
                try t.expectEqual(expected, try wordAt(result.output, n));
        }
    };
}

test "SSTORE refunds span call frames and ignore a write whose frame reverted" {
    // SSTORE(0, calldata[0]); if (calldata[1] != 0) REVERT(0, 0) else STOP
    const writer = [_]u8{
        0x60, 0,    0x35, 0x60, 0,    0x55,
        0x60, 0x20, 0x35, 0x60, 0x0d, 0x57,
        0x00, 0x5b, 0x60, 0,    0x60, 0,
        0xfd,
    };
    const Step = struct { value: u8, reverts: bool };

    // The compiled engine and the opcode handlers each keep the refund counter.
    inline for (.{ Evm, SteppingEvm }) |Vm| for (metering) |rules| for (rules.vectors, 0..) |vector, i| {
        // Every position for the discarded write; the last round has none.
        for (0..vector.writes.len + 2) |position| for (0..4) |discarded| {
            errdefer std.debug.print("{t} vector {d}: {any}, reverted write of {d} at {d}\n", .{
                rules.fork, i, vector, discarded, position,
            });
            var steps: [4]Step = undefined;
            var count: usize = 0;
            for (0..vector.writes.len + 1) |n| {
                if (n == position) {
                    steps[count] = .{ .value = @intCast(discarded), .reverts = true };
                    count += 1;
                }
                if (n < vector.writes.len) {
                    steps[count] = .{ .value = vector.writes[n], .reverts = false };
                    count += 1;
                }
            }

            var code: std.ArrayList(u8) = .empty;
            defer code.deinit(t.allocator);
            for (steps[0..count], 0..) |step, n| {
                try code.appendSlice(t.allocator, &.{ 0x60, step.value, 0x60, 0, 0x52 });
                try code.appendSlice(t.allocator, &.{ 0x60, @intFromBool(step.reverts), 0x60, 0x20, 0x52 });
                try code.appendSlice(t.allocator, &comptime callStep(target, 64));
                try code.appendSlice(t.allocator, &.{ 0x60, @intCast(0x40 + n), 0x53 }); // MSTORE8 status
            }
            try code.appendSlice(t.allocator, &.{ 0x60, @intCast(count), 0x60, 0x40, 0xf3 });

            var vm: Vm = undefined;
            try initVm(&vm, rules.fork);
            defer vm.deinit();
            try vm.code.put(driver, code.items);
            try vm.code.put(target, &writer);
            if (vector.original != 0) try vm.storage.storage.put(slotKey(target, 0), vector.original);

            const result = transact(&vm, driver, 0, &.{});
            try t.expect(result.success);
            try t.expectEqual(count, result.output.len);
            for (steps[0..count], result.output) |step, status|
                try t.expectEqual(@intFromBool(!step.reverts), status);
            try t.expectEqual(vector.refund, result.refund_counter);
            try t.expectEqual(vector.writes[vector.writes.len - 1], try vm.storage.get(target, 0));
        };
    };
}

// ---- SELFDESTRUCT lifecycle -------------------------------------------------------

const Lifecycle = struct {
    fork: Fork,
    /// EIP-6780: only a contract created in the same transaction is deleted.
    keeps_existing: bool,
    /// EIP-3529 removed the refund in London.
    refund: u64,
};
const lifecycles = [_]Lifecycle{
    .{ .fork = .BERLIN, .keeps_existing = false, .refund = 24000 },
    .{ .fork = .LONDON, .keeps_existing = false, .refund = 0 },
    .{ .fork = .SHANGHAI, .keeps_existing = false, .refund = 0 },
    .{ .fork = .CANCUN, .keeps_existing = true, .refund = 0 },
    .{ .fork = .OSAKA, .keeps_existing = true, .refund = 0 },
};

/// SELFDESTRUCT(beneficiary)
const destructible = [_]u8{0x73} ++ beneficiary.bytes ++ [_]u8{0xff};

/// SSTORE(0, 0xaa), then deploy `destructible`.
const destructible_init = [_]u8{ 0x60, 0xaa, 0x60, 0, 0x55, 0x75 } ++ destructible ++
    [_]u8{ 0x60, 0, 0x52, 0x60, destructible.len, 0x60, 32 - destructible.len, 0xf3 };

fn expectAccount(vm: *Evm, address: Address, code: []const u8, nonce: u64, balance: u256) !void {
    try t.expectEqualSlices(u8, code, vm.get_raw_code(address));
    try t.expectEqual(nonce, vm.getNonce(address));
    try t.expectEqual(balance, vm.get_balance(address));
}

test "SELFDESTRUCT of an existing contract deletes it before Cancun and only moves its balance after" {
    const slots = 64;
    // Destroy the target twice, then return its code size as seen by the same transaction.
    const code = comptime callStep(target, 0) ++ callStep(target, 0) ++ [_]u8{0x73} ++ target.bytes ++
        [_]u8{ 0x3b, 0x60, 0x40, 0x52, 0x60, 0x20, 0x52, 0x60, 0, 0x52, 0x60, 0x60, 0x60, 0, 0xf3 };

    for (lifecycles) |rules| {
        errdefer std.debug.print("fork {t}\n", .{rules.fork});
        var vm: Evm = undefined;
        try initVm(&vm, rules.fork);
        defer vm.deinit();
        try vm.code.put(driver, &code);
        try vm.balances.put(origin, 100);
        for ([_]Address{ target, neighbour }) |address| {
            try vm.code.put(address, &destructible);
            try vm.nonces.put(address, 5);
            try vm.balances.put(address, 1000);
            for (0..slots) |slot| try vm.storage.storage.put(slotKey(address, slot), slot + 1);
        }

        const first = transact(&vm, driver, 0, &.{});
        try t.expect(first.success);
        try t.expectEqual(1, try wordAt(first.output, 0));
        try t.expectEqual(1, try wordAt(first.output, 1));
        // Deletion happens at the end of the transaction, not when the opcode runs.
        try t.expectEqual(destructible.len, try wordAt(first.output, 2));
        // One refund per account, however often it self-destructs.
        try t.expectEqual(rules.refund, first.refund_counter);

        try t.expectEqual(1000, vm.get_balance(beneficiary));
        try expectAccount(&vm, neighbour, &destructible, 5, 1000);
        if (rules.keeps_existing) {
            try expectAccount(&vm, target, &destructible, 5, 0);
        } else {
            try expectAccount(&vm, target, &.{}, 0, 0);
        }
        for (0..slots) |slot| {
            try t.expectEqual(slot + 1, try vm.storage.get(neighbour, slot));
            const expected: u256 = if (rules.keeps_existing) slot + 1 else 0;
            try t.expectEqual(expected, try vm.storage.get(target, slot));
        }

        // A later payment runs the surviving contract, or rests in a codeless account.
        try t.expect(transact(&vm, target, 7, &.{}).success);
        try t.expectEqual(@as(u256, if (rules.keeps_existing) 0 else 7), vm.get_balance(target));
        try t.expectEqual(@as(u256, if (rules.keeps_existing) 1007 else 1000), vm.get_balance(beneficiary));
    }
}

test "SELFDESTRUCT of a contract created in the same transaction follows the outcome of its frame" {
    const Case = struct { calls: []const Address, destroyed: bool };
    const cases = [_]Case{
        .{ .calls = &.{}, .destroyed = false },
        .{ .calls = &.{committing}, .destroyed = true },
        .{ .calls = &.{reverting}, .destroyed = false },
        .{ .calls = &.{ reverting, committing }, .destroyed = true },
        .{ .calls = &.{ committing, reverting }, .destroyed = true },
    };
    // CALL(gas(), calldata[0], 0, 0, 0, 0, 0), then STOP or REVERT(0, 0).
    const forward = [_]u8{ 0x60, 0, 0x60, 0, 0x60, 0, 0x60, 0, 0x60, 0, 0x60, 0, 0x35, 0x5a, 0xf1 };
    const forward_stop = forward ++ [_]u8{0x00};
    const forward_revert = forward ++ [_]u8{ 0x60, 0, 0x60, 0, 0xfd };

    for (lifecycles) |rules| for (cases, 0..) |case, i| {
        errdefer std.debug.print("fork {t}, case {d}\n", .{ rules.fork, i });
        // CALLDATACOPY the init code, CREATE with the call value and store the address.
        var code: std.ArrayList(u8) = .empty;
        defer code.deinit(t.allocator);
        try code.appendSlice(t.allocator, &.{ 0x36, 0x60, 0, 0x60, 0, 0x37, 0x36, 0x60, 0, 0x34, 0xf0, 0x60, 0, 0x52 });
        for (case.calls) |address| {
            const step = if (address.equals(committing))
                comptime callStep(committing, 32)
            else
                comptime callStep(reverting, 32);
            try code.appendSlice(t.allocator, &step);
            try code.append(t.allocator, 0x50);
        }
        try code.appendSlice(t.allocator, &.{ 0x60, 0x20, 0x60, 0, 0xf3 });

        var vm: Evm = undefined;
        try initVm(&vm, rules.fork);
        defer vm.deinit();
        try vm.balances.put(origin, 1000);
        try vm.code.put(driver, code.items);
        try vm.code.put(committing, &forward_stop);
        try vm.code.put(reverting, &forward_revert);

        const result = transact(&vm, driver, 333, &destructible_init);
        try t.expect(result.success);
        const word = try wordAt(result.output, 0);
        try t.expect(word != 0);
        const child = Address.fromU256(word);
        try t.expectEqual(if (case.destroyed) rules.refund else 0, result.refund_counter);
        if (case.destroyed) {
            try expectAccount(&vm, child, &.{}, 0, 0);
            try t.expectEqual(0, try vm.storage.get(child, 0));
            try t.expectEqual(333, vm.get_balance(beneficiary));
            continue;
        }
        try expectAccount(&vm, child, &destructible, 1, 333);
        try t.expectEqual(0xaa, try vm.storage.get(child, 0));
        try t.expectEqual(0, vm.get_balance(beneficiary));

        // "Created in this transaction" must not leak into the next one.
        const later = transact(&vm, child, 0, &.{});
        try t.expect(later.success);
        try t.expectEqual(rules.refund, later.refund_counter);
        try t.expectEqual(333, vm.get_balance(beneficiary));
        if (rules.keeps_existing) {
            try expectAccount(&vm, child, &destructible, 1, 0);
            try t.expectEqual(0xaa, try vm.storage.get(child, 0));
        } else {
            try expectAccount(&vm, child, &.{}, 0, 0);
            try t.expectEqual(0, try vm.storage.get(child, 0));
        }
    };
}

test "CREATE2 redeploys over a destroyed contract before Cancun and collides with a surviving one after" {
    // CALLDATACOPY the init code; return CREATE2(0, 0, calldatasize, salt = 0).
    const factory = [_]u8{
        0x36, 0x60, 0, 0x60, 0,    0x37, 0x60, 0, 0x36, 0x60, 0, 0x60, 0,
        0xf5, 0x60, 0, 0x52, 0x60, 0x20, 0x60, 0, 0xf3,
    };
    for (lifecycles) |rules| {
        errdefer std.debug.print("fork {t}\n", .{rules.fork});
        var vm: Evm = undefined;
        try initVm(&vm, rules.fork);
        defer vm.deinit();
        try vm.code.put(driver, &factory);

        const word = try wordAt(transact(&vm, driver, 0, &destructible_init).output, 0);
        try t.expect(word != 0);
        const child = Address.fromU256(word);
        try expectAccount(&vm, child, &destructible, 1, 0);
        // State the constructor does not write, so only deletion can clear it.
        try vm.storage.storage.put(slotKey(child, 9), 0xbb);

        try t.expect(transact(&vm, child, 0, &.{}).success);
        const second = try wordAt(transact(&vm, driver, 0, &destructible_init).output, 0);
        try t.expectEqual(if (rules.keeps_existing) 0 else word, second);
        try expectAccount(&vm, child, &destructible, 1, 0);
        try t.expectEqual(0xaa, try vm.storage.get(child, 0));
        try t.expectEqual(@as(u256, if (rules.keeps_existing) 0xbb else 0), try vm.storage.get(child, 9));
    }
}

// ---- Engine agreement ---------------------------------------------------------------

/// Everything a transaction leaves behind that the choice of engine could disturb.
const Outcome = struct {
    success: bool,
    gas_left: u64,
    refund: u64,
    output: [64]u8 = @splat(0),
    output_len: usize,
    logs: usize,
    storage: [4]u256,
};

const Program = struct {
    code: [1024]u8 = undefined,
    len: usize = 0,

    fn emit(p: *Program, bytes: []const u8) void {
        @memcpy(p.code[p.len..][0..bytes.len], bytes);
        p.len += bytes.len;
    }

    fn pushWord(p: *Program, r: std.Random) void {
        switch (r.uintLessThan(u8, 6)) {
            0 => p.emit(&.{ 0x60, 0 }),
            1 => p.emit(&.{ 0x60, 1 }),
            2 => p.emit(&.{ 0x60, r.int(u8) }),
            3 => p.emit(&.{ 0x60, 0, 0x19 }), // all ones
            4 => p.emit(&.{ 0x60, 1, 0x60, 0xff, 0x1b }), // the sign bit
            else => {
                var word: [33]u8 = undefined;
                word[0] = 0x7f;
                r.bytes(word[1..]);
                p.emit(&word);
            },
        }
    }

    /// A statement that keeps four words on the stack.
    fn statement(p: *Program, r: std.Random, fork: Fork) void {
        const slot = r.uintLessThan(u8, 4);
        const offset = r.uintLessThan(u8, 96);
        const binary = [_]u8{
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0a, 0x0b, 0x10, 0x11, 0x12,
            0x13, 0x14, 0x16, 0x17, 0x18, 0x1a, 0x1b, 0x1c, 0x1d,
        };
        switch (r.uintLessThan(u8, if (fork.isAtLeast(.CANCUN)) 15 else 14)) {
            0, 1, 2 => { // DUPn, then a binary opcode
                p.emit(&.{ 0x80 + r.uintLessThan(u8, 4), binary[r.uintLessThan(usize, binary.len)] });
            },
            3 => { // replace the top word
                p.emit(&.{0x50});
                p.pushWord(r);
            },
            4 => p.emit(&.{0x90 + r.uintLessThan(u8, 3)}), // SWAPn
            5 => p.emit(&.{if (r.boolean()) 0x15 else 0x19}), // ISZERO, NOT
            6 => p.emit(&.{ 0x82, 0x82, if (r.boolean()) 0x08 else 0x09 }), // ADDMOD, MULMOD
            7 => p.emit(&.{ 0x60, slot, 0x54, 0x01 }), // top += SLOAD(slot)
            8 => p.emit(&.{ 0x80, 0x60, slot, 0x55 }), // SSTORE(slot, top)
            9 => p.emit(&.{ 0x60, r.uintLessThan(u8, 2), 0x60, slot, 0x55 }), // SSTORE(slot, 0 or 1)
            10 => p.emit(&.{ 0x80, 0x60, offset, if (r.boolean()) 0x52 else 0x53 }), // MSTORE, MSTORE8
            11 => p.emit(&.{ 0x60, offset, 0x51, 0x18 }), // top ^= MLOAD(offset)
            12 => p.emit(&.{ 0x60, offset, 0x60, slot, 0x20, 0x01 }), // top += KECCAK256
            13 => p.emit(&.{ if (r.boolean()) 0x5a else 0x59, 0x01 }), // top += GAS or MSIZE
            else => { // MCOPY(dst, src, size), usually overlapping
                const src = r.uintLessThan(u8, 96);
                p.emit(&.{ 0x60, r.uintLessThan(u8, 64), 0x60, src, 0x60, offset, 0x5e });
            },
        }
    }

    /// Four words, a counted loop, a skipped-or-not branch, then RETURN or REVERT.
    fn generate(p: *Program, r: std.Random, fork: Fork) void {
        p.len = 0;
        // Distinct bytes everywhere, or a misplaced copy would go unnoticed.
        for ([_]u8{ 0, 0x20, 0x40, 0x60 }) |offset| {
            var word: [33]u8 = undefined;
            word[0] = 0x7f;
            r.bytes(word[1..]);
            p.emit(&word);
            p.emit(&.{ 0x60, offset, 0x52 });
        }
        for (0..4) |_| p.pushWord(r);
        for (0..r.uintLessThan(usize, 6)) |_| p.statement(r, fork);

        // Memory word 0xe0 counts down, so statements cannot disturb it.
        p.emit(&.{ 0x60, r.intRangeAtMost(u8, 1, 40), 0x60, 0xe0, 0x52 });
        const top = std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(p.len)));
        p.emit(&.{0x5b});
        for (0..r.uintLessThan(usize, 5)) |_| p.statement(r, fork);
        p.emit(&.{ 0x60, 1, 0x60, 0xe0, 0x51, 0x03, 0x80, 0x60, 0xe0, 0x52, 0x61, top[0], top[1], 0x57 });

        p.emit(&.{ 0x80, 0x60, 1, 0x16, 0x61, 0, 0, 0x57 }); // if (top & 1) skip
        const patch = p.len - 3;
        for (0..r.uintLessThan(usize, 4)) |_| p.statement(r, fork);
        std.mem.writeInt(u16, p.code[patch..][0..2], @intCast(p.len), .big);
        p.emit(&.{0x5b});
        p.emit(&.{ 0x60, 0x20, 0x60, 0, 0xa0 }); // LOG0(0, 32)
        p.emit(&.{ 0x60, 0xe0, 0x60, 0, 0x20, 0x18 }); // top ^= KECCAK256 of all scratch memory
        p.emit(&.{ 0x60, 0, 0x52, 0x60, 0x20, 0x52, 0x60, 0x40, 0x60, 0 });
        p.emit(&.{if (r.uintLessThan(u8, 5) == 0) 0xfd else 0xf3});
    }
};

/// Two transactions on one VM, so the second starts from the first one's writes and
/// from whatever the compiled engine cached.
fn runEngine(comptime engine: Engine, fork: Fork, code: []const u8, gas: [2]u64) ![2]Outcome {
    var tracer = evm.Tracer.init(t.allocator);
    defer tracer.deinit();
    var vm: EngineVm(engine) = undefined;
    try initVm(&vm, fork);
    defer vm.deinit();
    if (engine == .traced) {
        tracer.max_entries = 1;
        tracer.enable();
        vm.setTracer(&tracer);
    }
    try vm.code.put(target, code);
    try vm.storage.storage.put(slotKey(target, 1), 1);
    try vm.storage.storage.put(slotKey(target, 2), std.math.maxInt(u256));

    var outcomes: [2]Outcome = undefined;
    for (&outcomes, gas) |*outcome, limit| {
        const result = transactWithGas(&vm, target, 0, &.{}, limit);
        outcome.* = .{
            .success = result.success,
            .gas_left = result.gas_left,
            .refund = result.refund_counter,
            .output_len = result.output.len,
            .logs = result.logs.len,
            .storage = undefined,
        };
        try t.expect(result.output.len <= outcome.output.len);
        @memcpy(outcome.output[0..result.output.len], result.output);
        for (&outcome.storage, 0..) |*word, slot| word.* = try vm.storage.get(target, slot);
    }
    return outcomes;
}

test "every engine executes looping stateful programs identically at any gas limit" {
    var prng = std.Random.DefaultPrng.init(0x5704_2200);
    const r = prng.random();
    var program = Program{};
    var succeeded: usize = 0;
    var failed: usize = 0;
    for (0..1500) |i| {
        const fork = ([_]Fork{ .ISTANBUL, .BERLIN, .LONDON, .CANCUN, .OSAKA })[i % 5];
        program.generate(r, fork);
        const code = program.code[0..program.len];
        errdefer std.debug.print("case {d} on {t}: {x}\n", .{ i, fork, code });

        const ample = try runEngine(.uncompiled, fork, code, .{ tx_gas, tx_gas });
        // Budgets around the real cost land out-of-gas on arbitrary opcodes.
        const used = tx_gas - ample[0].gas_left;
        const budgets = [_][2]u64{
            .{ tx_gas, tx_gas },
            .{ used, used },
            .{ used - 1, tx_gas },
            .{ r.uintAtMost(u64, used), r.uintAtMost(u64, used + 2300) },
        };
        for (budgets) |gas| {
            errdefer std.debug.print("gas {any}\n", .{gas});
            const reference = try runEngine(.traced, fork, code, gas);
            try t.expectEqualDeep(reference, try runEngine(.uncompiled, fork, code, gas));
            try t.expectEqualDeep(reference, try runEngine(.compiled, fork, code, gas));
            for (reference) |outcome| {
                if (outcome.success) succeeded += 1 else failed += 1;
            }
        }
    }
    // The campaign is only worth something if both results are common.
    try t.expect(succeeded > 2000 and failed > 2000);
}
