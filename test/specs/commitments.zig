//! The values a block header commits to: Merkle Patricia trie roots, the
//! state root, receipts and the logs bloom.
const std = @import("std");
const evm_mod = @import("evm");
const primitives = @import("voltaire");
const rlp = @import("rlp.zig");
const TestHost = @import("test_host.zig").TestHost;
const Address = primitives.Address.Address;
const Allocator = std.mem.Allocator;

pub const Leaf = struct {
    key: []const u8,
    value: []const u8,

    fn lessThan(_: void, a: Leaf, b: Leaf) bool {
        return std.mem.lessThan(u8, a.key, b.key);
    }
};

pub fn keccak(bytes: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(bytes, &hash, .{});
    return hash;
}

/// Root of the trie holding `leaves`, which this sorts. Keys must be distinct.
/// Nodes are allocated from `arena` and not freed.
pub fn trieRoot(arena: Allocator, leaves: []Leaf) ![32]u8 {
    if (leaves.len == 0) return keccak(&.{0x80});
    std.mem.sort(Leaf, leaves, {}, Leaf.lessThan);
    return keccak(try encodeNode(arena, leaves, 0));
}

/// Root of a trie keyed by `rlp(index)`: transactions, receipts, withdrawals.
pub fn indexedRoot(arena: Allocator, values: []const []const u8) ![32]u8 {
    const leaves = try arena.alloc(Leaf, values.len);
    for (values, leaves, 0..) |value, *leaf, i| {
        var key: std.ArrayList(u8) = .empty;
        try rlp.appendUint(&key, arena, i);
        leaf.* = .{ .key = key.items, .value = value };
    }
    return trieRoot(arena, leaves);
}

fn nibble(key: []const u8, index: usize) u4 {
    const byte = key[index / 2];
    return @truncate(if (index % 2 == 0) byte >> 4 else byte);
}

/// Encodes the node covering sorted `leaves`, which agree before `depth`.
fn encodeNode(arena: Allocator, leaves: []const Leaf, depth: usize) Allocator.Error![]const u8 {
    var fields: std.ArrayList(u8) = .empty;
    const first = leaves[0].key;
    if (leaves.len == 1) {
        try appendPath(&fields, arena, first, depth, first.len * 2, true);
        try rlp.appendString(&fields, arena, leaves[0].value);
        return rlp.list(arena, fields.items);
    }

    // The keys are sorted, so what the outer two share, all share.
    const last = leaves[leaves.len - 1].key;
    var shared = depth;
    while (shared < first.len * 2 and nibble(first, shared) == nibble(last, shared)) shared += 1;
    if (shared > depth) {
        try appendPath(&fields, arena, first, depth, shared, false);
        try appendChild(&fields, arena, try encodeNode(arena, leaves, shared));
        return rlp.list(arena, fields.items);
    }

    var rest = leaves;
    var value: []const u8 = &.{};
    if (first.len * 2 == depth) {
        value = rest[0].value;
        rest = rest[1..];
    }
    for (0..16) |branch| {
        var count: usize = 0;
        while (count < rest.len and nibble(rest[count].key, depth) == branch) count += 1;
        if (count == 0) {
            try rlp.appendString(&fields, arena, &.{});
        } else {
            try appendChild(&fields, arena, try encodeNode(arena, rest[0..count], depth + 1));
        }
        rest = rest[count..];
    }
    try rlp.appendString(&fields, arena, value);
    return rlp.list(arena, fields.items);
}

/// A child of at least 32 bytes is referenced by hash; a shorter one is inline.
fn appendChild(out: *std.ArrayList(u8), arena: Allocator, node: []const u8) !void {
    if (node.len < 32) return out.appendSlice(arena, node);
    try rlp.appendString(out, arena, &keccak(node));
}

/// Hex-prefix encoding of nibbles `from..to` of `key`.
fn appendPath(out: *std.ArrayList(u8), arena: Allocator, key: []const u8, from: usize, to: usize, is_leaf: bool) !void {
    var path: std.ArrayList(u8) = .empty;
    const flag: u8 = if (is_leaf) 0x20 else 0;
    var i = from;
    if ((to - from) % 2 == 1) {
        try path.append(arena, flag | 0x10 | nibble(key, i));
        i += 1;
    } else try path.append(arena, flag);
    while (i < to) : (i += 2) {
        try path.append(arena, @as(u8, nibble(key, i)) << 4 | nibble(key, i + 1));
    }
    try rlp.appendString(out, arena, path.items);
}

/// Root of the host's accounts. Empty accounts and zero slots are absent.
pub fn stateRoot(allocator: Allocator, host: *const TestHost) ![32]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var accounts = std.AutoHashMap(Address, std.ArrayList(Leaf)).init(arena);
    var balances = host.balances.iterator();
    while (balances.next()) |entry| {
        if (entry.value_ptr.* != 0) try accounts.put(entry.key_ptr.*, .empty);
    }
    var nonces = host.nonces.iterator();
    while (nonces.next()) |entry| {
        if (entry.value_ptr.* != 0) try accounts.put(entry.key_ptr.*, .empty);
    }
    var codes = host.code.iterator();
    while (codes.next()) |entry| {
        if (entry.value_ptr.*.len != 0) try accounts.put(entry.key_ptr.*, .empty);
    }
    var storage = host.storage.iterator();
    while (storage.next()) |entry| {
        if (entry.value_ptr.* == 0) continue;
        const account = try accounts.getOrPut(entry.key_ptr.address);
        if (!account.found_existing) account.value_ptr.* = .empty;
        var slot: [32]u8 = undefined;
        std.mem.writeInt(u256, &slot, entry.key_ptr.slot, .big);
        var value: std.ArrayList(u8) = .empty;
        try rlp.appendUint(&value, arena, entry.value_ptr.*);
        try account.value_ptr.append(arena, .{ .key = try arena.dupe(u8, &keccak(&slot)), .value = value.items });
    }

    var leaves: std.ArrayList(Leaf) = .empty;
    var it = accounts.iterator();
    while (it.next()) |entry| {
        const address = entry.key_ptr.*;
        var fields: std.ArrayList(u8) = .empty;
        try rlp.appendUint(&fields, arena, host.nonces.get(address) orelse 0);
        try rlp.appendUint(&fields, arena, host.balances.get(address) orelse 0);
        try rlp.appendString(&fields, arena, &try trieRoot(arena, entry.value_ptr.items));
        try rlp.appendString(&fields, arena, &keccak(host.code.get(address) orelse &.{}));
        try leaves.append(arena, .{
            .key = try arena.dupe(u8, &keccak(&address.bytes)),
            .value = try rlp.list(arena, fields.items),
        });
    }
    return trieRoot(arena, leaves.items);
}

/// RLP of `logs`, each encoded as [address, [topics], data].
pub fn encodeLogs(arena: Allocator, logs: []const evm_mod.Log) ![]const u8 {
    var items: std.ArrayList(u8) = .empty;
    for (logs) |log| {
        var topics: std.ArrayList(u8) = .empty;
        for (log.topics) |topic| {
            var word: [32]u8 = undefined;
            std.mem.writeInt(u256, &word, topic, .big);
            try rlp.appendString(&topics, arena, &word);
        }
        var fields: std.ArrayList(u8) = .empty;
        try rlp.appendString(&fields, arena, &log.address.bytes);
        try fields.appendSlice(arena, try rlp.list(arena, topics.items));
        try rlp.appendString(&fields, arena, log.data);
        try items.appendSlice(arena, try rlp.list(arena, fields.items));
    }
    return rlp.list(arena, items.items);
}

pub const DecodeError = error{ InvalidRlp, WithdrawalsNotRead, FieldOverflow64, OutOfMemory };

/// Trie values of a block's transactions and withdrawals.
pub const Body = struct {
    transactions: []const []const u8,
    withdrawals: []const []const u8,
};

/// Decodes `block`: [header, transactions, ommers], and from Shanghai a list of
/// withdrawals. The result borrows from `block`.
pub fn decodeBody(arena: Allocator, block: []const u8, has_withdrawals: bool) DecodeError!Body {
    const outer = try rlp.item(block);
    if (!outer.is_list or outer.encoded_len != block.len) return error.InvalidRlp;
    const fields = try rlp.listItems(arena, outer.payload);
    if (has_withdrawals and fields.len == 3) return error.WithdrawalsNotRead;
    if (fields.len != @as(usize, if (has_withdrawals) 4 else 3)) return error.InvalidRlp;
    for (fields) |field| {
        if (!(try rlp.item(field)).is_list) return error.InvalidRlp;
    }

    const raw_transactions = try rlp.listItems(arena, (try rlp.item(fields[1])).payload);
    const transactions = try arena.alloc([]const u8, raw_transactions.len);
    for (raw_transactions, transactions) |raw, *value| {
        const item = try rlp.item(raw);
        // A typed transaction is a string holding type ++ payload (EIP-2718).
        value.* = if (item.is_list) raw else item.payload;
        if (value.len == 0) return error.InvalidRlp;
    }

    const withdrawals: []const []const u8 = if (has_withdrawals) try rlp.listItems(arena, (try rlp.item(fields[3])).payload) else &.{};
    for (withdrawals) |raw| {
        const item = try rlp.item(raw);
        if (!item.is_list) return error.InvalidRlp;
        const values = try rlp.listItems(arena, item.payload);
        if (values.len != 4) return error.InvalidRlp;
        // [index, validator index, address, amount], integers of 64 bits.
        for ([_]usize{ 0, 1, 3 }) |i| {
            const value = try rlp.item(values[i]);
            if (value.is_list) return error.InvalidRlp;
            if (value.payload.len > 8) return error.FieldOverflow64;
        }
    }
    return .{ .transactions = transactions, .withdrawals = withdrawals };
}

pub const Bloom = [256]u8;

fn addToBloom(bloom: *Bloom, bytes: []const u8) void {
    const hash = keccak(bytes);
    for (0..3) |i| {
        const bit = std.mem.readInt(u16, hash[i * 2 ..][0..2], .big) & 0x7ff;
        bloom[255 - bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
    }
}

/// What executing a block's transactions produced.
pub const BlockResult = struct {
    gas_used: u64 = 0,
    bloom: Bloom = @splat(0),
    receipts: std.ArrayList([]const u8) = .empty,

    /// Records the receipt of an included transaction (EIP-658, EIP-2718).
    pub fn add(self: *BlockResult, arena: Allocator, tx_type: u8, succeeded: bool, gas_used: u64, logs: []const evm_mod.Log) !void {
        self.gas_used += gas_used;
        var bloom: Bloom = @splat(0);
        for (logs) |log| {
            addToBloom(&bloom, &log.address.bytes);
            for (log.topics) |topic| {
                var word: [32]u8 = undefined;
                std.mem.writeInt(u256, &word, topic, .big);
                addToBloom(&bloom, &word);
            }
        }
        for (&self.bloom, bloom) |*all, byte| all.* |= byte;

        var fields: std.ArrayList(u8) = .empty;
        try rlp.appendUint(&fields, arena, @intFromBool(succeeded));
        try rlp.appendUint(&fields, arena, self.gas_used);
        try rlp.appendString(&fields, arena, &bloom);
        try fields.appendSlice(arena, try encodeLogs(arena, logs));
        var receipt: std.ArrayList(u8) = .empty;
        if (tx_type != 0) try receipt.append(arena, tx_type);
        try receipt.appendSlice(arena, try rlp.list(arena, fields.items));
        try self.receipts.append(arena, receipt.items);
    }
};

fn expectRoot(expected: []const u8, actual: [32]u8) !void {
    var bytes: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, expected);
    try std.testing.expectEqualSlices(u8, &bytes, &actual);
}

test "trie roots match the Ethereum trie test vectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectRoot("56e81f171bcc55a6ff8345e692c0f86e5b48e01b996cadc001622fb5e363b421", try trieRoot(a, &.{}));

    // ethereum/tests TrieTests/trieanyorder.json: singleItem, dogs, puppy, foo
    // and smallValues, whose nodes are short enough to be stored inline.
    var single = [_]Leaf{.{ .key = "A", .value = &@as([50]u8, @splat('a')) }};
    try expectRoot("d23786fb4a010da3ce639d66d5e904a11dbc02746d1ce25029e53290cabf28ab", try trieRoot(a, &single));
    var dogs = [_]Leaf{ .{ .key = "doe", .value = "reindeer" }, .{ .key = "dog", .value = "puppy" }, .{ .key = "dogglesworth", .value = "cat" } };
    try expectRoot("8aad789dff2f538bca5d8ea56e8abe10f4c7ba3a5dea95fea4cd6e7c3a1168d3", try trieRoot(a, &dogs));
    var puppy = [_]Leaf{ .{ .key = "do", .value = "verb" }, .{ .key = "horse", .value = "stallion" }, .{ .key = "doge", .value = "coin" }, .{ .key = "dog", .value = "puppy" } };
    try expectRoot("5991bb8c6514148a29db676a14ac506cd2cd5775ace63c30a4fe457715e9ac84", try trieRoot(a, &puppy));
    var foo = [_]Leaf{ .{ .key = "foo", .value = "bar" }, .{ .key = "food", .value = "bass" } };
    try expectRoot("17beaa1648bafa633cda809c90c04af50fc8aed3cb40d16efbddee6fdf63c4c3", try trieRoot(a, &foo));
    var small = [_]Leaf{ .{ .key = "be", .value = "e" }, .{ .key = "dog", .value = "puppy" }, .{ .key = "bed", .value = "d" } };
    try expectRoot("3f67c7a47520f79faa29255d2d3c084a7a6df0453116ed7232ff10277a8be68b", try trieRoot(a, &small));
}

test "decodeBody returns trie values and names what does not decode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // [header, [legacy tx [1], typed tx 0x02 ++ []], ommers, [withdrawal]]
    const withdrawal = [_]u8{ 0xc4, 0x01, 0x02, 0x80, 0x03 };
    const good = [_]u8{ 0xce, 0xc0, 0xc5, 0xc1, 0x01, 0x82, 0x02, 0xc0, 0xc0, 0xc5 } ++ withdrawal;
    const body = try decodeBody(a, &good, true);
    try std.testing.expectEqual(@as(usize, 2), body.transactions.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xc1, 0x01 }, body.transactions[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0xc0 }, body.transactions[1]);
    try std.testing.expectEqual(@as(usize, 1), body.withdrawals.len);
    try std.testing.expectEqualSlices(u8, &withdrawal, body.withdrawals[0]);

    // Withdrawals belong to Shanghai and later only.
    try std.testing.expectError(error.InvalidRlp, decodeBody(a, &good, false));
    try std.testing.expectError(error.WithdrawalsNotRead, decodeBody(a, &.{ 0xc3, 0xc0, 0xc0, 0xc0 }, true));
    // A withdrawal amount of 8 bytes fits; 9 bytes do not.
    const wide = [_]u8{ 0xd1, 0xc0, 0xc0, 0xc0, 0xcd, 0xcc, 0x01, 0x02, 0x80, 0x88 } ++ [_]u8{1} ++ @as([7]u8, @splat(0));
    try std.testing.expectEqual(@as(usize, 18), wide.len);
    _ = try decodeBody(a, &wide, true);
    const overflow = [_]u8{ 0xd2, 0xc0, 0xc0, 0xc0, 0xce, 0xcd, 0x01, 0x02, 0x80, 0x89 } ++ [_]u8{1} ++ @as([8]u8, @splat(0));
    try std.testing.expectError(error.FieldOverflow64, decodeBody(a, &overflow, true));
    // Trailing bytes and an empty transaction string.
    try std.testing.expectError(error.InvalidRlp, decodeBody(a, &.{ 0xc4, 0xc0, 0xc0, 0xc0, 0xc0, 0x00 }, true));
    try std.testing.expectError(error.InvalidRlp, decodeBody(a, &.{ 0xc5, 0xc0, 0xc1, 0x80, 0xc0, 0xc0 }, true));
}
