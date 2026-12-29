//! One EVMC execute() invocation. Transaction state and child checkpoints
//! stay in the client's host, even when it chooses another VM for a child.
const std = @import("std");
const evmc = @import("evmc_adapter.zig");
const Address = @import("voltaire").Address;
const Addr = evmc.EvmcAddress;
const Word = evmc.EvmcBytes32;
const Self = @This();

host: *const evmc.EvmcHostInterface,
ctx: ?*evmc.EvmcHostContext,
depth: i32,

/// No host pointer or callback dispatch in regular Zig and WASM builds.
pub inline fn get(evm: anytype) ?*const Self {
    const E = @TypeOf(evm.*);
    if (comptime !@hasField(E, "evmc_frame") or @FieldType(E, "evmc_frame") == void) return null;
    return if (evm.evmc_frame) |*frame| frame else null;
}

pub fn warmAccount(self: Self, address: Address) bool {
    return self.host.access_account(self.ctx, &Addr.fromAddress(address)) == .warm;
}

pub fn warmSlot(self: Self, address: Address, slot: u256) bool {
    return self.host.access_storage(self.ctx, &Addr.fromAddress(address), &Word.fromU256(slot)) == .warm;
}

pub fn getTransient(self: Self, address: Address, slot: u256) u256 {
    const a = Addr.fromAddress(address);
    return self.host.get_transient_storage(self.ctx, &a, &Word.fromU256(slot)).toU256();
}

pub fn setTransient(self: Self, address: Address, slot: u256, value: u256) void {
    const a = Addr.fromAddress(address);
    self.host.set_transient_storage(self.ctx, &a, &Word.fromU256(slot), &Word.fromU256(value));
}

/// The host orders logs across messages, so send each one when it is emitted.
pub fn emitLog(self: Self, address: Address, topics: []const u256, data: []const u8) void {
    var words: [4]Word = undefined;
    for (topics, words[0..topics.len]) |topic, *word| word.* = Word.fromU256(topic);
    const a = Addr.fromAddress(address);
    self.host.emit_log(self.ctx, &a, if (data.len == 0) null else data.ptr, data.len, &words, topics.len);
}

/// Write a slot and return its value at transaction start, for gas and refunds.
/// Only the host sees earlier messages. It reports how the write relates to that
/// value, not the value itself, so this returns one that is priced the same.
/// The host reverts the write if the frame then runs out of gas.
pub fn setStorage(self: Self, address: Address, slot: u256, current: u256, value: u256) u256 {
    const a = Addr.fromAddress(address);
    return switch (self.host.set_storage(self.ctx, &a, &Word.fromU256(slot), &Word.fromU256(value))) {
        .assigned, .added, .added_deleted => 0,
        .deleted, .modified => current,
        .deleted_restored, .modified_restored => value,
        // Nonzero, and different from both. One of the two is zero here.
        .deleted_added, .modified_deleted => if (current | value == 1) 2 else 1,
    };
}

pub fn blockHash(self: Self, number: u256) u256 {
    const height = std.math.cast(i64, number) orelse return 0;
    return self.host.get_block_hash(self.ctx, height).toU256();
}

pub fn selfDestruct(self: Self, address: Address, beneficiary: Address) bool {
    return self.host.selfdestruct(self.ctx, &Addr.fromAddress(address), &Addr.fromAddress(beneficiary));
}

/// Keep a copy of return/revert data after releasing the client's result.
fn invoke(self: Self, evm: anytype, msg: evmc.EvmcMessage) @TypeOf(evm.*).CallResult {
    const res = self.host.call(self.ctx, &msg);
    defer if (res.release) |release| release(&res);
    const failure: @TypeOf(evm.*).CallResult = .{ .success = false, .gas_left = 0, .output = &.{} };
    if (res.status_code != .success and res.status_code != .revert) return failure;
    if (res.gas_left < 0 or res.gas_left > msg.gas) return failure;
    const success = res.status_code == .success;
    const creating = msg.kind == .create or msg.kind == .create2;
    var output: []const u8 = &.{};
    if (res.output_size != 0 and !(success and creating)) {
        const data = res.output_data orelse return failure;
        output = evm.tx_arena.allocator().dupe(u8, data[0..res.output_size]) catch {
            evm.oom_latch.tripped = true;
            return failure;
        };
    }
    if (success) evm.gas_refund +|= res.gas_refund;
    return .{
        .success = success,
        .gas_left = @intCast(res.gas_left),
        .output = output,
        .created_address = if (success and creating) res.create_address.toAddress() else null,
    };
}

pub fn call(
    self: Self,
    evm: anytype,
    params: @TypeOf(evm.*).CallParams,
    sender: Address,
    recipient: Address,
    value: u256,
    is_static: bool,
    resolved: @TypeOf(evm.*).ResolvedCode,
) @TypeOf(evm.*).CallResult {
    const gas = params.getGas();
    const input = params.getInput();
    const failed: @TypeOf(evm.*).CallResult = .{ .success = false, .gas_left = gas, .output = &.{} };
    if (self.depth >= 1024) return failed;
    var flags: u32 = if (is_static) evmc.EVMC_STATIC else 0;
    if (resolved.is_delegated) flags |= evmc.EVMC_DELEGATED;
    return self.invoke(evm, .{
        .kind = switch (params) {
            .call, .staticcall => .call,
            .delegatecall => .delegatecall,
            .callcode => .callcode,
            else => return failed,
        },
        .flags = flags,
        .depth = self.depth + 1,
        .gas = std.math.cast(i64, gas) orelse return failed,
        .recipient = Addr.fromAddress(recipient),
        .sender = Addr.fromAddress(sender),
        .input_data = if (input.len == 0) null else input.ptr,
        .input_size = input.len,
        .value = Word.fromU256(value),
        .create2_salt = .{},
        .code_address = Addr.fromAddress(resolved.address),
    });
}

pub fn create(
    self: Self,
    evm: anytype,
    caller: Address,
    value: u256,
    init_code: []const u8,
    gas: u64,
    salt: ?u256,
) @TypeOf(evm.*).CreateResult {
    if (self.depth >= 1024) return .{ .gas_left = gas };
    const result = self.invoke(evm, .{
        .kind = if (salt == null) .create else .create2,
        .flags = 0,
        .depth = self.depth + 1,
        .gas = std.math.cast(i64, gas) orelse return .{ .gas_left = gas },
        .recipient = .{},
        .sender = Addr.fromAddress(caller),
        .input_data = if (init_code.len == 0) null else init_code.ptr,
        .input_size = init_code.len,
        .value = Word.fromU256(value),
        .create2_salt = Word.fromU256(salt orelse 0),
        .code_address = .{},
    });
    return .{
        .address = result.created_address orelse .{ .bytes = @splat(0) },
        .success = result.success,
        .gas_left = result.gas_left,
        .output = result.output,
    };
}
