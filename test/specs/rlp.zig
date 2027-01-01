//! Minimal RLP reading and writing for fixture transactions and blocks.
const std = @import("std");

/// One RLP item at the start of a byte string.
pub const Item = struct {
    /// Header plus payload length.
    encoded_len: usize,
    payload: []const u8,
    is_list: bool,
};

pub fn item(bytes: []const u8) !Item {
    if (bytes.len == 0) return error.InvalidRlp;
    const prefix = bytes[0];
    if (prefix < 0x80) return .{ .encoded_len = 1, .payload = bytes[0..1], .is_list = false };
    const is_list = prefix >= 0xc0;
    const short: usize = prefix - @as(u8, if (is_list) 0xc0 else 0x80);
    var header: usize = 1;
    var len: usize = short;
    if (short > 55) {
        const len_of_len = short - 55;
        if (len_of_len > @sizeOf(usize) or bytes.len < 1 + len_of_len) return error.InvalidRlp;
        len = 0;
        for (bytes[1 .. 1 + len_of_len]) |b| len = (len << 8) | b;
        header += len_of_len;
    }
    if (bytes.len - header < len) return error.InvalidRlp;
    return .{ .encoded_len = header + len, .payload = bytes[header .. header + len], .is_list = is_list };
}

/// Splits a list payload into the raw encodings of its items.
pub fn listItems(allocator: std.mem.Allocator, payload: []const u8) ![]const []const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(allocator);
    var rest = payload;
    while (rest.len > 0) {
        const next = try item(rest);
        try items.append(allocator, rest[0..next.encoded_len]);
        rest = rest[next.encoded_len..];
    }
    return items.toOwnedSlice(allocator);
}

/// Decodes a big-endian unsigned integer item.
pub fn uint(comptime T: type, raw: []const u8) !T {
    const field = try item(raw);
    if (field.is_list or field.payload.len > @sizeOf(T)) return error.InvalidTransactionFormat;
    var value: T = 0;
    for (field.payload) |b| value = (value << 8) | b;
    return value;
}

pub fn appendHeader(out: *std.ArrayList(u8), allocator: std.mem.Allocator, offset: u8, len: usize) !void {
    if (len < 56) return out.append(allocator, offset + @as(u8, @intCast(len)));
    var buf: [@sizeOf(usize)]u8 = undefined;
    std.mem.writeInt(usize, &buf, len, .big);
    const skip = @clz(len) / 8;
    try out.append(allocator, offset + 55 + @as(u8, @intCast(buf.len - skip)));
    try out.appendSlice(allocator, buf[skip..]);
}

pub fn appendString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
    if (bytes.len == 1 and bytes[0] < 0x80) return out.append(allocator, bytes[0]);
    try appendHeader(out, allocator, 0x80, bytes.len);
    try out.appendSlice(allocator, bytes);
}

pub fn appendUint(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u256) !void {
    var buf: [32]u8 = undefined;
    std.mem.writeInt(u256, &buf, value, .big);
    try appendString(out, allocator, buf[@clz(value) / 8 ..]);
}

/// keccak256 of `prefix ++ rlp(list(items))`, where items are raw encodings.
pub fn hashList(allocator: std.mem.Allocator, prefix: []const u8, items: []const []const u8) ![32]u8 {
    var payload_len: usize = 0;
    for (items) |raw| payload_len += raw.len;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, prefix);
    try appendHeader(&out, allocator, 0xc0, payload_len);
    for (items) |raw| try out.appendSlice(allocator, raw);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(out.items, &hash, .{});
    return hash;
}

/// RLP list whose items are already encoded and concatenated in `payload`.
pub fn list(allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendHeader(&out, allocator, 0xc0, payload.len);
    try out.appendSlice(allocator, payload);
    return out.toOwnedSlice(allocator);
}

test "item rejects truncated input" {
    try std.testing.expectError(error.InvalidRlp, item(&.{ 0x82, 0x01 }));
    try std.testing.expectError(error.InvalidRlp, item(&.{ 0xb8, 0x40 }));
    const pair = try item(&.{ 0xc2, 0x01, 0x02 });
    try std.testing.expect(pair.is_list);
    try std.testing.expectEqual(@as(usize, 3), pair.encoded_len);
}
