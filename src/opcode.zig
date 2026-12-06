const std = @import("std");

/// EIP-7843 (Amsterdam+) SLOTNUM opcode byte.
pub const SLOTNUM: u8 = 0x4b;
/// EIP-8024 (Amsterdam+) DUPN opcode byte.
pub const DUPN: u8 = 0xe6;
/// EIP-8024 (Amsterdam+) SWAPN opcode byte.
pub const SWAPN: u8 = 0xe7;
/// EIP-8024 (Amsterdam+) EXCHANGE opcode byte.
pub const EXCHANGE: u8 = 0xe8;

/// Comptime-packed opcode name table: single flat string blob + [256]u16 descriptors
/// (bits 0..11 = byte offset, bits 12..15 = byte length) instead of a 160-arm code switch.
const NameTable = struct {
    const Entry = struct { op: u8, name: []const u8 };
    const entries = [_]Entry{
        .{ .op = 0x00, .name = "STOP" },           .{ .op = 0x01, .name = "ADD" },
        .{ .op = 0x02, .name = "MUL" },            .{ .op = 0x03, .name = "SUB" },
        .{ .op = 0x04, .name = "DIV" },            .{ .op = 0x05, .name = "SDIV" },
        .{ .op = 0x06, .name = "MOD" },            .{ .op = 0x07, .name = "SMOD" },
        .{ .op = 0x08, .name = "ADDMOD" },         .{ .op = 0x09, .name = "MULMOD" },
        .{ .op = 0x0a, .name = "EXP" },            .{ .op = 0x0b, .name = "SIGNEXTEND" },
        .{ .op = 0x10, .name = "LT" },             .{ .op = 0x11, .name = "GT" },
        .{ .op = 0x12, .name = "SLT" },            .{ .op = 0x13, .name = "SGT" },
        .{ .op = 0x14, .name = "EQ" },             .{ .op = 0x15, .name = "ISZERO" },
        .{ .op = 0x16, .name = "AND" },            .{ .op = 0x17, .name = "OR" },
        .{ .op = 0x18, .name = "XOR" },            .{ .op = 0x19, .name = "NOT" },
        .{ .op = 0x1a, .name = "BYTE" },           .{ .op = 0x1b, .name = "SHL" },
        .{ .op = 0x1c, .name = "SHR" },            .{ .op = 0x1d, .name = "SAR" },
        .{ .op = 0x1e, .name = "CLZ" },            .{ .op = 0x20, .name = "KECCAK256" },
        .{ .op = 0x30, .name = "ADDRESS" },        .{ .op = 0x31, .name = "BALANCE" },
        .{ .op = 0x32, .name = "ORIGIN" },         .{ .op = 0x33, .name = "CALLER" },
        .{ .op = 0x34, .name = "CALLVALUE" },      .{ .op = 0x35, .name = "CALLDATALOAD" },
        .{ .op = 0x36, .name = "CALLDATASIZE" },   .{ .op = 0x37, .name = "CALLDATACOPY" },
        .{ .op = 0x38, .name = "CODESIZE" },       .{ .op = 0x39, .name = "CODECOPY" },
        .{ .op = 0x3a, .name = "GASPRICE" },       .{ .op = 0x3b, .name = "EXTCODESIZE" },
        .{ .op = 0x3c, .name = "EXTCODECOPY" },    .{ .op = 0x3d, .name = "RETURNDATASIZE" },
        .{ .op = 0x3e, .name = "RETURNDATACOPY" }, .{ .op = 0x3f, .name = "EXTCODEHASH" },
        .{ .op = 0x40, .name = "BLOCKHASH" },      .{ .op = 0x41, .name = "COINBASE" },
        .{ .op = 0x42, .name = "TIMESTAMP" },      .{ .op = 0x43, .name = "NUMBER" },
        .{ .op = 0x44, .name = "DIFFICULTY" },     .{ .op = 0x45, .name = "GASLIMIT" },
        .{ .op = 0x46, .name = "CHAINID" },        .{ .op = 0x47, .name = "SELFBALANCE" },
        .{ .op = 0x48, .name = "BASEFEE" },        .{ .op = 0x49, .name = "BLOBHASH" },
        .{ .op = 0x4a, .name = "BLOBBASEFEE" },    .{ .op = 0x4b, .name = "SLOTNUM" },
        .{ .op = 0x50, .name = "POP" },            .{ .op = 0x51, .name = "MLOAD" },
        .{ .op = 0x52, .name = "MSTORE" },         .{ .op = 0x53, .name = "MSTORE8" },
        .{ .op = 0x54, .name = "SLOAD" },          .{ .op = 0x55, .name = "SSTORE" },
        .{ .op = 0x56, .name = "JUMP" },           .{ .op = 0x57, .name = "JUMPI" },
        .{ .op = 0x58, .name = "PC" },             .{ .op = 0x59, .name = "MSIZE" },
        .{ .op = 0x5a, .name = "GAS" },            .{ .op = 0x5b, .name = "JUMPDEST" },
        .{ .op = 0x5c, .name = "TLOAD" },          .{ .op = 0x5d, .name = "TSTORE" },
        .{ .op = 0x5e, .name = "MCOPY" },          .{ .op = 0x5f, .name = "PUSH0" },
        .{ .op = 0x60, .name = "PUSH1" },          .{ .op = 0x61, .name = "PUSH2" },
        .{ .op = 0x62, .name = "PUSH3" },          .{ .op = 0x63, .name = "PUSH4" },
        .{ .op = 0x64, .name = "PUSH5" },          .{ .op = 0x65, .name = "PUSH6" },
        .{ .op = 0x66, .name = "PUSH7" },          .{ .op = 0x67, .name = "PUSH8" },
        .{ .op = 0x68, .name = "PUSH9" },          .{ .op = 0x69, .name = "PUSH10" },
        .{ .op = 0x6a, .name = "PUSH11" },         .{ .op = 0x6b, .name = "PUSH12" },
        .{ .op = 0x6c, .name = "PUSH13" },         .{ .op = 0x6d, .name = "PUSH14" },
        .{ .op = 0x6e, .name = "PUSH15" },         .{ .op = 0x6f, .name = "PUSH16" },
        .{ .op = 0x70, .name = "PUSH17" },         .{ .op = 0x71, .name = "PUSH18" },
        .{ .op = 0x72, .name = "PUSH19" },         .{ .op = 0x73, .name = "PUSH20" },
        .{ .op = 0x74, .name = "PUSH21" },         .{ .op = 0x75, .name = "PUSH22" },
        .{ .op = 0x76, .name = "PUSH23" },         .{ .op = 0x77, .name = "PUSH24" },
        .{ .op = 0x78, .name = "PUSH25" },         .{ .op = 0x79, .name = "PUSH26" },
        .{ .op = 0x7a, .name = "PUSH27" },         .{ .op = 0x7b, .name = "PUSH28" },
        .{ .op = 0x7c, .name = "PUSH29" },         .{ .op = 0x7d, .name = "PUSH30" },
        .{ .op = 0x7e, .name = "PUSH31" },         .{ .op = 0x7f, .name = "PUSH32" },
        .{ .op = 0x80, .name = "DUP1" },           .{ .op = 0x81, .name = "DUP2" },
        .{ .op = 0x82, .name = "DUP3" },           .{ .op = 0x83, .name = "DUP4" },
        .{ .op = 0x84, .name = "DUP5" },           .{ .op = 0x85, .name = "DUP6" },
        .{ .op = 0x86, .name = "DUP7" },           .{ .op = 0x87, .name = "DUP8" },
        .{ .op = 0x88, .name = "DUP9" },           .{ .op = 0x89, .name = "DUP10" },
        .{ .op = 0x8a, .name = "DUP11" },          .{ .op = 0x8b, .name = "DUP12" },
        .{ .op = 0x8c, .name = "DUP13" },          .{ .op = 0x8d, .name = "DUP14" },
        .{ .op = 0x8e, .name = "DUP15" },          .{ .op = 0x8f, .name = "DUP16" },
        .{ .op = 0x90, .name = "SWAP1" },          .{ .op = 0x91, .name = "SWAP2" },
        .{ .op = 0x92, .name = "SWAP3" },          .{ .op = 0x93, .name = "SWAP4" },
        .{ .op = 0x94, .name = "SWAP5" },          .{ .op = 0x95, .name = "SWAP6" },
        .{ .op = 0x96, .name = "SWAP7" },          .{ .op = 0x97, .name = "SWAP8" },
        .{ .op = 0x98, .name = "SWAP9" },          .{ .op = 0x99, .name = "SWAP10" },
        .{ .op = 0x9a, .name = "SWAP11" },         .{ .op = 0x9b, .name = "SWAP12" },
        .{ .op = 0x9c, .name = "SWAP13" },         .{ .op = 0x9d, .name = "SWAP14" },
        .{ .op = 0x9e, .name = "SWAP15" },         .{ .op = 0x9f, .name = "SWAP16" },
        .{ .op = 0xa0, .name = "LOG0" },           .{ .op = 0xa1, .name = "LOG1" },
        .{ .op = 0xa2, .name = "LOG2" },           .{ .op = 0xa3, .name = "LOG3" },
        .{ .op = 0xa4, .name = "LOG4" },           .{ .op = 0xaa, .name = "APPROVE" },
        .{ .op = 0xb0, .name = "TXPARAMLOAD" },    .{ .op = 0xb1, .name = "TXPARAMSIZE" },
        .{ .op = 0xb2, .name = "TXPARAMCOPY" },    .{ .op = 0xb3, .name = "FRAMEDATALOAD" },
        .{ .op = 0xb4, .name = "FRAMEDATACOPY" },  .{ .op = 0xb5, .name = "FRAMEPARAM" },
        .{ .op = 0xe6, .name = "DUPN" },           .{ .op = 0xe7, .name = "SWAPN" },
        .{ .op = 0xe8, .name = "EXCHANGE" },       .{ .op = 0xf0, .name = "CREATE" },
        .{ .op = 0xf1, .name = "CALL" },           .{ .op = 0xf2, .name = "CALLCODE" },
        .{ .op = 0xf3, .name = "RETURN" },         .{ .op = 0xf4, .name = "DELEGATECALL" },
        .{ .op = 0xf5, .name = "CREATE2" },        .{ .op = 0xfa, .name = "STATICCALL" },
        .{ .op = 0xfd, .name = "REVERT" },         .{ .op = 0xfe, .name = "INVALID" },
        .{ .op = 0xff, .name = "SELFDESTRUCT" },
    };

    const blob_len = blk: {
        var n: usize = "UNKNOWN".len;
        for (entries) |e| n += e.name.len;
        break :blk n;
    };

    const blob: [blob_len]u8 = blk: {
        @setEvalBranchQuota(10_000);
        var buf: [blob_len]u8 = undefined;
        @memcpy(buf[0.."UNKNOWN".len], "UNKNOWN");
        var pos: usize = "UNKNOWN".len;
        for (entries) |e| {
            @memcpy(buf[pos .. pos + e.name.len], e.name);
            pos += e.name.len;
        }
        break :blk buf;
    };

    const desc: [256]u16 = blk: {
        @setEvalBranchQuota(10_000);
        var table: [256]u16 = @splat(@as(u16, "UNKNOWN".len) << 12);
        var pos: usize = "UNKNOWN".len;
        for (entries) |e| {
            table[e.op] = @as(u16, @intCast(pos)) | (@as(u16, @intCast(e.name.len)) << 12);
            pos += e.name.len;
        }
        break :blk table;
    };
};

/// Get the name of an opcode
pub fn getOpName(opcode: u8) []const u8 {
    const d = NameTable.desc[opcode];
    const start: usize = d & 0x0fff;
    const len: usize = d >> 12;
    return NameTable.blob[start .. start + len];
}

// Tests
test "getOpName: arithmetic opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("STOP", getOpName(0x00));
    try testing.expectEqualStrings("ADD", getOpName(0x01));
    try testing.expectEqualStrings("MUL", getOpName(0x02));
    try testing.expectEqualStrings("SUB", getOpName(0x03));
    try testing.expectEqualStrings("DIV", getOpName(0x04));
    try testing.expectEqualStrings("SDIV", getOpName(0x05));
    try testing.expectEqualStrings("MOD", getOpName(0x06));
    try testing.expectEqualStrings("SMOD", getOpName(0x07));
    try testing.expectEqualStrings("ADDMOD", getOpName(0x08));
    try testing.expectEqualStrings("MULMOD", getOpName(0x09));
    try testing.expectEqualStrings("EXP", getOpName(0x0a));
    try testing.expectEqualStrings("SIGNEXTEND", getOpName(0x0b));
}

test "getOpName: comparison opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("LT", getOpName(0x10));
    try testing.expectEqualStrings("GT", getOpName(0x11));
    try testing.expectEqualStrings("SLT", getOpName(0x12));
    try testing.expectEqualStrings("SGT", getOpName(0x13));
    try testing.expectEqualStrings("EQ", getOpName(0x14));
    try testing.expectEqualStrings("ISZERO", getOpName(0x15));
}

test "getOpName: bitwise opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("AND", getOpName(0x16));
    try testing.expectEqualStrings("OR", getOpName(0x17));
    try testing.expectEqualStrings("XOR", getOpName(0x18));
    try testing.expectEqualStrings("NOT", getOpName(0x19));
    try testing.expectEqualStrings("BYTE", getOpName(0x1a));
    try testing.expectEqualStrings("SHL", getOpName(0x1b));
    try testing.expectEqualStrings("SHR", getOpName(0x1c));
    try testing.expectEqualStrings("SAR", getOpName(0x1d));
    try testing.expectEqualStrings("CLZ", getOpName(0x1e));
}

test "getOpName: hash opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("KECCAK256", getOpName(0x20));
}

test "getOpName: context opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("ADDRESS", getOpName(0x30));
    try testing.expectEqualStrings("BALANCE", getOpName(0x31));
    try testing.expectEqualStrings("ORIGIN", getOpName(0x32));
    try testing.expectEqualStrings("CALLER", getOpName(0x33));
    try testing.expectEqualStrings("CALLVALUE", getOpName(0x34));
    try testing.expectEqualStrings("CALLDATALOAD", getOpName(0x35));
    try testing.expectEqualStrings("CALLDATASIZE", getOpName(0x36));
    try testing.expectEqualStrings("CALLDATACOPY", getOpName(0x37));
    try testing.expectEqualStrings("CODESIZE", getOpName(0x38));
    try testing.expectEqualStrings("CODECOPY", getOpName(0x39));
    try testing.expectEqualStrings("GASPRICE", getOpName(0x3a));
    try testing.expectEqualStrings("EXTCODESIZE", getOpName(0x3b));
    try testing.expectEqualStrings("EXTCODECOPY", getOpName(0x3c));
    try testing.expectEqualStrings("RETURNDATASIZE", getOpName(0x3d));
    try testing.expectEqualStrings("RETURNDATACOPY", getOpName(0x3e));
    try testing.expectEqualStrings("EXTCODEHASH", getOpName(0x3f));
}

test "getOpName: block opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("BLOCKHASH", getOpName(0x40));
    try testing.expectEqualStrings("COINBASE", getOpName(0x41));
    try testing.expectEqualStrings("TIMESTAMP", getOpName(0x42));
    try testing.expectEqualStrings("NUMBER", getOpName(0x43));
    try testing.expectEqualStrings("DIFFICULTY", getOpName(0x44));
    try testing.expectEqualStrings("GASLIMIT", getOpName(0x45));
    try testing.expectEqualStrings("CHAINID", getOpName(0x46));
    try testing.expectEqualStrings("SELFBALANCE", getOpName(0x47));
    try testing.expectEqualStrings("BASEFEE", getOpName(0x48));
    try testing.expectEqualStrings("BLOBHASH", getOpName(0x49));
    try testing.expectEqualStrings("BLOBBASEFEE", getOpName(0x4a));
    try testing.expectEqualStrings("SLOTNUM", getOpName(0x4b));
}

test "getOpName: stack and memory opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("POP", getOpName(0x50));
    try testing.expectEqualStrings("MLOAD", getOpName(0x51));
    try testing.expectEqualStrings("MSTORE", getOpName(0x52));
    try testing.expectEqualStrings("MSTORE8", getOpName(0x53));
    try testing.expectEqualStrings("SLOAD", getOpName(0x54));
    try testing.expectEqualStrings("SSTORE", getOpName(0x55));
    try testing.expectEqualStrings("JUMP", getOpName(0x56));
    try testing.expectEqualStrings("JUMPI", getOpName(0x57));
    try testing.expectEqualStrings("PC", getOpName(0x58));
    try testing.expectEqualStrings("MSIZE", getOpName(0x59));
    try testing.expectEqualStrings("GAS", getOpName(0x5a));
    try testing.expectEqualStrings("JUMPDEST", getOpName(0x5b));
    try testing.expectEqualStrings("TLOAD", getOpName(0x5c));
    try testing.expectEqualStrings("TSTORE", getOpName(0x5d));
    try testing.expectEqualStrings("MCOPY", getOpName(0x5e));
}

test "getOpName: PUSH opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("PUSH0", getOpName(0x5f));
    try testing.expectEqualStrings("PUSH1", getOpName(0x60));
    try testing.expectEqualStrings("PUSH2", getOpName(0x61));
    try testing.expectEqualStrings("PUSH16", getOpName(0x6f));
    try testing.expectEqualStrings("PUSH32", getOpName(0x7f));
}

test "getOpName: DUP opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("DUP1", getOpName(0x80));
    try testing.expectEqualStrings("DUP2", getOpName(0x81));
    try testing.expectEqualStrings("DUP8", getOpName(0x87));
    try testing.expectEqualStrings("DUP16", getOpName(0x8f));
}

test "getOpName: SWAP opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("SWAP1", getOpName(0x90));
    try testing.expectEqualStrings("SWAP2", getOpName(0x91));
    try testing.expectEqualStrings("SWAP8", getOpName(0x97));
    try testing.expectEqualStrings("SWAP16", getOpName(0x9f));
    try testing.expectEqualStrings("DUPN", getOpName(0xe6));
    try testing.expectEqualStrings("SWAPN", getOpName(0xe7));
    try testing.expectEqualStrings("EXCHANGE", getOpName(0xe8));
}

test "getOpName: LOG opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("LOG0", getOpName(0xa0));
    try testing.expectEqualStrings("LOG1", getOpName(0xa1));
    try testing.expectEqualStrings("LOG2", getOpName(0xa2));
    try testing.expectEqualStrings("LOG3", getOpName(0xa3));
    try testing.expectEqualStrings("LOG4", getOpName(0xa4));
}

test "getOpName: system opcodes" {
    const testing = std.testing;
    try testing.expectEqualStrings("CREATE", getOpName(0xf0));
    try testing.expectEqualStrings("CALL", getOpName(0xf1));
    try testing.expectEqualStrings("CALLCODE", getOpName(0xf2));
    try testing.expectEqualStrings("RETURN", getOpName(0xf3));
    try testing.expectEqualStrings("DELEGATECALL", getOpName(0xf4));
    try testing.expectEqualStrings("CREATE2", getOpName(0xf5));
    try testing.expectEqualStrings("STATICCALL", getOpName(0xfa));
    try testing.expectEqualStrings("REVERT", getOpName(0xfd));
    try testing.expectEqualStrings("INVALID", getOpName(0xfe));
    try testing.expectEqualStrings("SELFDESTRUCT", getOpName(0xff));
}

test "getOpName: invalid opcodes return UNKNOWN" {
    const testing = std.testing;
    try testing.expectEqualStrings("UNKNOWN", getOpName(0x0c));
    try testing.expectEqualStrings("UNKNOWN", getOpName(0x21));
    try testing.expectEqualStrings("UNKNOWN", getOpName(0xa5));
    try testing.expectEqualStrings("UNKNOWN", getOpName(0xf6));
    try testing.expectEqualStrings("UNKNOWN", getOpName(0xfb));
    try testing.expectEqualStrings("UNKNOWN", getOpName(0xfc));
}
