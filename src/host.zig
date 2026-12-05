/// Host interface and implementations for Evm
///
/// NOTE: This module provides a minimal host interface for testing purposes.
/// The EVM's inner_call method now uses CallParams/CallResult directly and does not
/// go through this host interface - it handles nested calls internally.
const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address.Address;

/// Minimal host interface for external state access (balances, storage, code, nonces)
/// NOTE: This is NOT used for nested calls - EVM.inner_call handles those directly
pub const HostInterface = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        getBalance: *const fn (ptr: *anyopaque, address: Address) u256,
        setBalance: *const fn (ptr: *anyopaque, address: Address, balance: u256) void,
        getCode: *const fn (ptr: *anyopaque, address: Address) []const u8,
        setCode: *const fn (ptr: *anyopaque, address: Address, code: []const u8) void,
        getStorage: *const fn (ptr: *anyopaque, address: Address, slot: u256) u256,
        setStorage: *const fn (ptr: *anyopaque, address: Address, slot: u256, value: u256) void,
        getNonce: *const fn (ptr: *anyopaque, address: Address) u64,
        setNonce: *const fn (ptr: *anyopaque, address: Address, nonce: u64) void,
        accountExists: ?*const fn (ptr: *anyopaque, address: Address) bool = null,
        accountHasStorage: ?*const fn (ptr: *anyopaque, address: Address) bool = null,
        deleteAccount: ?*const fn (ptr: *anyopaque, address: Address) void = null,
    };

    pub fn getBalance(self: HostInterface, address: Address) u256 {
        return self.vtable.getBalance(self.ptr, address);
    }

    pub fn setBalance(self: HostInterface, address: Address, balance: u256) void {
        self.vtable.setBalance(self.ptr, address, balance);
    }

    pub fn getCode(self: HostInterface, address: Address) []const u8 {
        return self.vtable.getCode(self.ptr, address);
    }

    pub fn setCode(self: HostInterface, address: Address, code: []const u8) void {
        self.vtable.setCode(self.ptr, address, code);
    }

    pub fn getStorage(self: HostInterface, address: Address, slot: u256) u256 {
        return self.vtable.getStorage(self.ptr, address, slot);
    }

    pub fn setStorage(self: HostInterface, address: Address, slot: u256, value: u256) void {
        self.vtable.setStorage(self.ptr, address, slot, value);
    }

    pub fn getNonce(self: HostInterface, address: Address) u64 {
        return self.vtable.getNonce(self.ptr, address);
    }

    pub fn setNonce(self: HostInterface, address: Address, nonce: u64) void {
        self.vtable.setNonce(self.ptr, address, nonce);
    }

    pub fn accountExists(self: HostInterface, address: Address) bool {
        if (self.vtable.accountExists) |exists| {
            return exists(self.ptr, address);
        }
        return self.getBalance(address) != 0 or
            self.getNonce(address) != 0 or
            self.getCode(address).len != 0 or
            self.accountHasStorage(address);
    }

    pub fn accountHasStorage(self: HostInterface, address: Address) bool {
        if (self.vtable.accountHasStorage) |has_storage| {
            return has_storage(self.ptr, address);
        }
        return false;
    }

    /// Remove an account: balance, nonce, code, and every storage slot.
    ///
    /// The fallback cannot enumerate storage, so it only zeroes balance, nonce,
    /// and code. A host that stores slots must provide `VTable.deleteAccount`;
    /// otherwise a destroyed-then-recreated account reads its old storage.
    pub fn deleteAccount(self: HostInterface, address: Address) void {
        if (self.vtable.deleteAccount) |delete| {
            delete(self.ptr, address);
            return;
        }
        self.setBalance(address, 0);
        self.setCode(address, &[_]u8{});
        self.setNonce(address, 0);
    }
};

test "HostInterface fallback existence/delete semantics and custom vtable overrides" {
    const testing = std.testing;
    const MockHost = struct {
        balance: u256 = 0,
        nonce: u64 = 0,
        code: []const u8 = &.{},
        slot0: u256 = 0,
        custom_deleted: bool = false,

        fn getBalance(ptr: *anyopaque, _: Address) u256 {
            return @as(*@This(), @ptrCast(@alignCast(ptr))).balance;
        }
        fn setBalance(ptr: *anyopaque, _: Address, val: u256) void {
            @as(*@This(), @ptrCast(@alignCast(ptr))).balance = val;
        }
        fn getCode(ptr: *anyopaque, _: Address) []const u8 {
            return @as(*@This(), @ptrCast(@alignCast(ptr))).code;
        }
        fn setCode(ptr: *anyopaque, _: Address, val: []const u8) void {
            @as(*@This(), @ptrCast(@alignCast(ptr))).code = val;
        }
        fn getStorage(ptr: *anyopaque, _: Address, _: u256) u256 {
            return @as(*@This(), @ptrCast(@alignCast(ptr))).slot0;
        }
        fn setStorage(ptr: *anyopaque, _: Address, _: u256, val: u256) void {
            @as(*@This(), @ptrCast(@alignCast(ptr))).slot0 = val;
        }
        fn getNonce(ptr: *anyopaque, _: Address) u64 {
            return @as(*@This(), @ptrCast(@alignCast(ptr))).nonce;
        }
        fn setNonce(ptr: *anyopaque, _: Address, val: u64) void {
            @as(*@This(), @ptrCast(@alignCast(ptr))).nonce = val;
        }
        fn deleteCustom(ptr: *anyopaque, _: Address) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.balance = 0;
            self.nonce = 0;
            self.code = &.{};
            self.slot0 = 0;
            self.custom_deleted = true;
        }
    };

    const addr = Address.fromU256(0x42);
    var mock = MockHost{};
    const fallback_vtable = HostInterface.VTable{
        .getBalance = MockHost.getBalance,
        .setBalance = MockHost.setBalance,
        .getCode = MockHost.getCode,
        .setCode = MockHost.setCode,
        .getStorage = MockHost.getStorage,
        .setStorage = MockHost.setStorage,
        .getNonce = MockHost.getNonce,
        .setNonce = MockHost.setNonce,
    };
    const host = HostInterface{ .ptr = &mock, .vtable = &fallback_vtable };

    try testing.expect(!host.accountExists(addr));
    try testing.expect(!host.accountHasStorage(addr));
    host.setBalance(addr, 100);
    host.setNonce(addr, 3);
    host.setCode(addr, &.{0x60});
    host.setStorage(addr, 0, 999);
    try testing.expect(host.accountExists(addr));
    try testing.expectEqual(@as(u256, 999), host.getStorage(addr, 0));

    // Fallback deleteAccount zeroes balance/nonce/code.
    host.deleteAccount(addr);
    try testing.expect(!host.accountExists(addr));
    try testing.expectEqual(@as(u256, 0), host.getBalance(addr));
    try testing.expectEqual(@as(u64, 0), host.getNonce(addr));
    try testing.expectEqual(@as(usize, 0), host.getCode(addr).len);

    // Custom deleteAccount vtable hook also clears storage.
    const custom_vtable = HostInterface.VTable{
        .getBalance = MockHost.getBalance,
        .setBalance = MockHost.setBalance,
        .getCode = MockHost.getCode,
        .setCode = MockHost.setCode,
        .getStorage = MockHost.getStorage,
        .setStorage = MockHost.setStorage,
        .getNonce = MockHost.getNonce,
        .setNonce = MockHost.setNonce,
        .deleteAccount = MockHost.deleteCustom,
    };
    const custom_host = HostInterface{ .ptr = &mock, .vtable = &custom_vtable };
    custom_host.deleteAccount(addr);
    try testing.expect(mock.custom_deleted);
    try testing.expectEqual(@as(u256, 0), custom_host.getStorage(addr, 0));
}
