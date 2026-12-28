/// EIP-2929 Warm/Cold Access Tracking
///
/// This module manages the warm/cold access state for addresses and storage slots
/// according to EIP-2929. It's EVM-specific logic, not a primitive type.
const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address.Address;
const StorageKey = primitives.State.StorageKey;
const AccessList = primitives.AccessList.AccessList;
const gas_constants = primitives.GasConstants;
const Allocator = std.mem.Allocator;
const evm_mod = @import("evm.zig");
const storage_mod = @import("storage.zig");
const hardfork_hooks = @import("hardfork_hooks.zig");
const u256_math = @import("u256_math.zig");

/// Manages warm/cold access state for EIP-2929.
/// Reuses `AutoHashMap(Address, void)` and `storage.SlotMap` paired with linear
/// insertion journals so nested-call snapshots are O(1) zero-allocation length
/// checkpoints without instantiating duplicate `ArrayHashMap` types.
pub const AccessListManager = struct {
    allocator: Allocator,
    warm_addresses: storage_mod.AddressMap(void),
    warm_storage_slots: storage_mod.SlotMap,
    addr_journal: std.ArrayList(Address) = .empty,
    slot_journal: std.ArrayList(StorageKey) = .empty,
    /// When set (Berlin+), active precompiles for this hardfork are implicitly warm in O(1)
    /// without inserting ~20 addresses into `warm_addresses` on every transaction.
    precompile_hardfork: ?primitives.Hardfork = null,

    /// Initialize empty access list manager
    pub fn init(allocator: Allocator) AccessListManager {
        return .{
            .allocator = allocator,
            .warm_addresses = storage_mod.AddressMap(void).init(allocator),
            .warm_storage_slots = storage_mod.SlotMap.init(allocator),
            .addr_journal = .empty,
            .slot_journal = .empty,
            .precompile_hardfork = null,
        };
    }

    /// Clean up resources
    pub fn deinit(self: *AccessListManager) void {
        self.warm_addresses.deinit();
        self.warm_storage_slots.deinit();
        self.addr_journal.deinit(self.allocator);
        self.slot_journal.deinit(self.allocator);
    }

    /// O(1) check whether `addr` is an implicitly-warm active precompile.
    /// Rejects non-precompile addresses in 2 loads (first 18 bytes != 0).
    pub inline fn isPrecompileWarm(self: *const AccessListManager, addr: Address) bool {
        const hf = self.precompile_hardfork orelse return false;
        const head0 = std.mem.readInt(u64, addr.bytes[0..8], .little);
        const head1 = std.mem.readInt(u64, addr.bytes[8..16], .little);
        const head2 = std.mem.readInt(u16, addr.bytes[16..18], .little);
        if ((head0 | head1 | head2) != 0) return false;
        return evm_mod.isPrecompileAddress(addr, hf);
    }

    /// Mark `addr` warm (with rollback journal). Returns true if already warm.
    pub inline fn warmAddress(self: *AccessListManager, addr: Address) !bool {
        if (self.isPrecompileWarm(addr)) return true;
        const entry = try self.warm_addresses.getOrPut(addr);
        if (entry.found_existing) return true;
        self.addr_journal.append(self.allocator, addr) catch |err| {
            _ = self.warm_addresses.remove(addr);
            return err;
        };
        return false;
    }

    /// Mark storage `key` warm (with rollback journal). Returns true if already warm.
    pub inline fn warmStorageSlot(self: *AccessListManager, key: StorageKey) !bool {
        const entry = try self.warm_storage_slots.getOrPut(key);
        if (entry.found_existing) return true;
        entry.value_ptr.* = 0;
        self.slot_journal.append(self.allocator, key) catch |err| {
            _ = self.warm_storage_slots.remove(key);
            return err;
        };
        return false;
    }

    /// Access an address and return gas cost (Berlin..Osaka: warm=100, cold=2600;
    /// Amsterdam EIP-8038: warm=100, cold=3000).
    pub fn access_address(self: *AccessListManager, addr: Address) !u64 {
        const schedule = if (self.precompile_hardfork) |hf|
            hardfork_hooks.GasSchedule.forFork(hf)
        else
            &hardfork_hooks.GasSchedule.prague;
        return if (try self.warmAddress(addr))
            schedule.warm_access
        else
            schedule.cold_account_access;
    }

    /// Access a storage slot and return gas cost (warm=100, cold=2100)
    /// EIP-2929: First access is cold, subsequent accesses are warm
    pub fn access_storage_slot(self: *AccessListManager, addr: Address, slot: u256) !u64 {
        const schedule = if (self.precompile_hardfork) |hf|
            hardfork_hooks.GasSchedule.forFork(hf)
        else
            &hardfork_hooks.GasSchedule.prague;
        const key = StorageKey{ .address = addr.bytes, .slot = slot };
        return if (try self.warmStorageSlot(key))
            schedule.warm_access
        else
            schedule.cold_storage_access;
    }

    /// Pre-warm multiple addresses (marks them as already accessed)
    pub fn pre_warm_addresses(self: *AccessListManager, addresses: []const Address) !void {
        for (addresses) |addr| {
            _ = try self.warmAddress(addr);
        }
    }

    /// Pre-warm multiple storage slots (marks them as already accessed)
    pub fn pre_warm_storage_slots(self: *AccessListManager, slots: []const StorageKey) !void {
        for (slots) |slot| {
            _ = try self.warmStorageSlot(slot);
        }
    }

    /// Pre-warm from EIP-2930 access list
    pub fn pre_warm_from_access_list(self: *AccessListManager, access_list: AccessList) !void {
        for (access_list) |entry| {
            // Pre-warm address
            _ = try self.warmAddress(entry.address);

            // Pre-warm storage keys (convert Hash to u256)
            for (entry.storage_keys) |key_hash| {
                const slot = u256_math.readBe(&key_hash);
                const key = StorageKey{ .address = entry.address.bytes, .slot = slot };
                _ = try self.warmStorageSlot(key);
            }
        }
    }

    /// Compatibility wrapper for camelCase API expected by spec runner
    /// Delegates to snake_case implementation to avoid duplicate logic
    pub fn preWarmFromAccessList(self: *AccessListManager, access_list: AccessList) !void {
        return self.pre_warm_from_access_list(access_list);
    }
    /// Check if address is warm
    pub fn is_address_warm(self: *const AccessListManager, addr: Address) bool {
        if (self.isPrecompileWarm(addr)) return true;
        return self.warm_addresses.contains(addr);
    }

    /// Check if storage slot is warm
    pub fn is_storage_slot_warm(self: *const AccessListManager, addr: Address, slot: u256) bool {
        const key = StorageKey{ .address = addr.bytes, .slot = slot };
        return self.warm_storage_slots.contains(key);
    }

    /// Clear all warm sets (call at transaction boundaries).
    /// Warm state does not persist across transactions per EIP-2929.
    pub fn clear(self: *AccessListManager) void {
        self.warm_addresses.clearRetainingCapacity();
        self.warm_storage_slots.clearRetainingCapacity();
        self.addr_journal.clearRetainingCapacity();
        self.slot_journal.clearRetainingCapacity();
        self.precompile_hardfork = null;
    }

    /// Create O(1) zero-allocation snapshot for nested call revert handling.
    /// Warm sets only grow during a call frame and are truncated back on revert.
    pub fn snapshot(self: *const AccessListManager) !AccessListSnapshot {
        return .{
            .addresses_len = self.addr_journal.items.len,
            .slots_len = self.slot_journal.items.len,
        };
    }

    /// Restore from snapshot in O(k) time with zero allocations (k = newly warmed entries).
    pub fn restore(self: *AccessListManager, snap: AccessListSnapshot) !void {
        while (self.addr_journal.items.len > snap.addresses_len) {
            _ = self.warm_addresses.remove(self.addr_journal.pop().?);
        }
        while (self.slot_journal.items.len > snap.slots_len) {
            _ = self.warm_storage_slots.remove(self.slot_journal.pop().?);
        }
    }
};

/// O(1) checkpoint of warm sets for nested call revert handling.
pub const AccessListSnapshot = struct {
    addresses_len: usize,
    slots_len: usize,

    /// Release snapshot resources (no-op; kept for API compatibility).
    pub fn deinit(_: *AccessListSnapshot) void {}
};

test "AccessListManager: init creates empty warm sets" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    try std.testing.expectEqual(@as(usize, 0), manager.warm_addresses.count());
    try std.testing.expectEqual(@as(usize, 0), manager.warm_storage_slots.count());
}

test "AccessListManager: warmAddress journals only explicitly warmed addresses" {
    var manager = AccessListManager.init(std.testing.allocator);
    defer manager.deinit();

    const precompile = evm_mod.P256VERIFY_ADDRESS;
    const ordinary = Address.fromU256(0x101);
    manager.precompile_hardfork = .OSAKA;
    const before = try manager.snapshot();
    try std.testing.expect(manager.is_address_warm(precompile));
    try std.testing.expect(try manager.warmAddress(precompile));
    try std.testing.expectEqual(@as(u64, 100), try manager.access_address(precompile));
    try std.testing.expectEqual(before, try manager.snapshot());
    try std.testing.expectEqual(0, manager.warm_addresses.count());

    try std.testing.expect(!try manager.warmAddress(ordinary));
    try std.testing.expect(try manager.warmAddress(ordinary));
    try std.testing.expectEqual(1, manager.addr_journal.items.len);
    try manager.restore(before);
    try std.testing.expect(!manager.is_address_warm(ordinary));
    try std.testing.expect(manager.is_address_warm(precompile));

    manager.clear();
    manager.precompile_hardfork = .PRAGUE;
    try std.testing.expect(!try manager.warmAddress(precompile));
    try std.testing.expect(try manager.warmAddress(precompile));
}

test "AccessListManager: access_address returns cold then warm" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr = Address{ .bytes = @as([20]u8, @splat(1)) };
    const cold = try manager.access_address(addr);
    try std.testing.expectEqual(gas_constants.ColdAccountAccessCost, cold);

    const warm = try manager.access_address(addr);
    try std.testing.expectEqual(gas_constants.WarmStorageReadCost, warm);
}

test "AccessListManager: access_storage_slot returns cold then warm" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr = Address{ .bytes = @as([20]u8, @splat(2)) };
    const slot: u256 = 42;
    const cold = try manager.access_storage_slot(addr, slot);
    try std.testing.expectEqual(gas_constants.ColdSloadCost, cold);

    const warm = try manager.access_storage_slot(addr, slot);
    try std.testing.expectEqual(gas_constants.WarmStorageReadCost, warm);
}

test "AccessListManager: pre_warm_addresses marks warm" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr1 = Address{ .bytes = @as([20]u8, @splat(1)) };
    const addr2 = Address{ .bytes = @as([20]u8, @splat(2)) };
    const addresses = [_]Address{ addr1, addr2 };

    try manager.pre_warm_addresses(&addresses);

    try std.testing.expect(manager.is_address_warm(addr1));
    try std.testing.expect(manager.is_address_warm(addr2));
}

test "AccessListManager: pre_warm_storage_slots marks warm" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr = Address{ .bytes = @as([20]u8, @splat(3)) };
    const slot1: u256 = 1;
    const slot2: u256 = 2;
    const slots = [_]StorageKey{
        .{ .address = addr.bytes, .slot = slot1 },
        .{ .address = addr.bytes, .slot = slot2 },
    };

    try manager.pre_warm_storage_slots(&slots);

    try std.testing.expect(manager.is_storage_slot_warm(addr, slot1));
    try std.testing.expect(manager.is_storage_slot_warm(addr, slot2));
}

test "AccessListManager: pre_warm_from_access_list marks addresses and slots" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr = Address{ .bytes = @as([20]u8, @splat(4)) };
    const slot_hash: primitives.Hash.Hash = @as([32]u8, @splat(0xaa));
    const access_list = [_]primitives.AccessList.AccessListEntry{
        .{
            .address = addr,
            .storage_keys = &[_]primitives.Hash.Hash{slot_hash},
        },
    };

    try manager.pre_warm_from_access_list(&access_list);

    try std.testing.expect(manager.is_address_warm(addr));
    const slot = std.mem.readInt(u256, &slot_hash, .big);
    try std.testing.expect(manager.is_storage_slot_warm(addr, slot));
}

test "AccessListManager: clear resets warm state" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr = Address{ .bytes = @as([20]u8, @splat(5)) };
    const slot: u256 = 7;
    _ = try manager.access_address(addr);
    _ = try manager.access_storage_slot(addr, slot);

    manager.clear();

    try std.testing.expect(!manager.is_address_warm(addr));
    try std.testing.expect(!manager.is_storage_slot_warm(addr, slot));
}

test "AccessListManager: snapshot and restore" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();

    const addr1 = Address{ .bytes = @as([20]u8, @splat(6)) };
    const addr2 = Address{ .bytes = @as([20]u8, @splat(7)) };

    _ = try manager.access_address(addr1);

    var snap = try manager.snapshot();
    defer snap.deinit();

    _ = try manager.access_address(addr2);
    try std.testing.expect(manager.is_address_warm(addr2));

    try manager.restore(snap);
    try std.testing.expect(manager.is_address_warm(addr1));
    try std.testing.expect(!manager.is_address_warm(addr2));

    // Nested snapshot + revert + re-warm test
    const addr3 = Address{ .bytes = @as([20]u8, @splat(8)) };
    const snap1 = try manager.snapshot();
    _ = try manager.access_address(addr2);
    _ = try manager.access_storage_slot(addr2, 99);
    const snap2 = try manager.snapshot();
    _ = try manager.access_address(addr3);
    _ = try manager.access_storage_slot(addr3, 100);
    try manager.restore(snap2);
    try std.testing.expect(manager.is_address_warm(addr2));
    try std.testing.expect(manager.is_storage_slot_warm(addr2, 99));
    try std.testing.expect(!manager.is_address_warm(addr3));
    try std.testing.expect(!manager.is_storage_slot_warm(addr3, 100));
    // Re-warming addr3 after revert must charge cold cost
    try std.testing.expectEqual(gas_constants.ColdAccountAccessCost, try manager.access_address(addr3));
    try manager.restore(snap1);
    try std.testing.expect(manager.is_address_warm(addr1));
    try std.testing.expect(!manager.is_address_warm(addr2));
    try std.testing.expect(!manager.is_address_warm(addr3));
    try std.testing.expect(!manager.is_storage_slot_warm(addr2, 99));
}

test "AccessListManager: Amsterdam EIP-8038 cold account access is 3000" {
    const allocator = std.testing.allocator;
    var manager = AccessListManager.init(allocator);
    defer manager.deinit();
    manager.precompile_hardfork = .AMSTERDAM;

    const addr = Address{ .bytes = @as([20]u8, @splat(0x42)) };
    try std.testing.expectEqual(@as(u64, 3000), try manager.access_address(addr));
    try std.testing.expectEqual(@as(u64, 100), try manager.access_address(addr));
    try std.testing.expectEqual(@as(u64, 2100), try manager.access_storage_slot(addr, 1));
    try std.testing.expectEqual(@as(u64, 100), try manager.access_storage_slot(addr, 1));
}
