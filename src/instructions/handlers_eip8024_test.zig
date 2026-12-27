//! Execution-level tests for the EIP-8024 (Amsterdam+) opcodes DUPN, SWAPN and EXCHANGE.
//! Expected results come from the EIP's execution vectors and its reference encoders.
const std = @import("std");
const testing = std.testing;
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;
const Address = primitives.Address.Address;
const Evm = @import("../evm.zig").Evm(.{});
const Frame = @import("../frame.zig").Frame(.{});

/// Run `code` on `depth` words, where the item at 1-based depth `d` holds `d`.
/// Returns the resulting stack, bottom first.
fn run(code: []const u8, fork: Hardfork, gas: i64, depth: usize, out: []u256) ![]u256 {
    var evm: Evm = undefined;
    try evm.init(testing.allocator, null, fork, null, primitives.ZERO_ADDRESS, 0, null);
    defer evm.deinit();
    try evm.initTransactionState(null);
    const to = Address.fromU256(0x2222);
    var frame = try Frame.init(testing.allocator, code, gas, to, to, 0, &.{}, @ptrCast(&evm), fork, false);
    defer frame.deinit();
    var d = depth;
    while (d > 0) : (d -= 1) try frame.pushStack(d);
    try frame.execute();
    const items = frame.stack.items;
    @memcpy(out[0..items.len], items);
    return out[0..items.len];
}

fn expectSwap(op: u8, imm: u8, depth: usize, a: usize, b: usize) !void {
    var buf: [1024]u256 = undefined;
    const stack = try run(&.{ op, imm }, .AMSTERDAM, 3, depth, &buf);
    try testing.expectEqual(depth, stack.len);
    for (1..depth + 1) |d| {
        const source = if (d == a) b else if (d == b) a else d;
        try testing.expectEqual(@as(u256, source), stack[depth - d]);
    }
}

fn expectHalt(err: anyerror, op: u8, imm: u8, fork: Hardfork, gas: i64, depth: usize) !void {
    var buf: [1024]u256 = undefined;
    try testing.expectError(err, run(&.{ op, imm }, fork, gas, depth, &buf));
}

test "EIP-8024: published execution vectors" {
    const Vector = struct { hex: []const u8, stack: []const u256 };
    const zeros = @as([16]u256, @splat(0));
    const vectors = [_]Vector{
        .{ .hex = "60016000808080808080808080808080808080e680", .stack = &([_]u256{1} ++ zeros ++ [_]u256{1}) },
        .{ .hex = "600160008080808080808080808080808080806002e780", .stack = &([_]u256{2} ++ zeros ++ [_]u256{1}) },
        .{ .hex = "600060016002e88e", .stack = &.{ 1, 0, 2 } },
        .{ .hex = "60008080e88e15", .stack = &.{ 0, 0, 1 } },
        .{ .hex = "600456e65b", .stack = &.{} },
    };
    for (vectors) |v| {
        var code: [64]u8 = undefined;
        var buf: [1024]u256 = undefined;
        const stack = try run(try std.fmt.hexToBytes(&code, v.hex), .AMSTERDAM, 1000, 0, &buf);
        try testing.expectEqualSlices(u256, v.stack, stack);
    }
}

test "EIP-8024: DUPN and SWAPN at every depth 17..235, with exact stack requirements" {
    for (17..236) |n| {
        const imm: u8 = @intCast((n + 111) % 256); // encode_single
        var buf: [1024]u256 = undefined;
        const stack = try run(&.{ 0xe6, imm }, .AMSTERDAM, 3, n, &buf);
        try testing.expectEqual(n + 1, stack.len);
        try testing.expectEqual(@as(u256, n), stack[n]);
        try expectHalt(error.StackUnderflow, 0xe6, imm, .AMSTERDAM, 3, n - 1);
        try expectSwap(0xe7, imm, n + 1, 1, n + 1);
        try expectHalt(error.StackUnderflow, 0xe7, imm, .AMSTERDAM, 3, n);
    }
}

test "EIP-8024: EXCHANGE at every encodable pair, with exact stack requirements" {
    for (1..15) |n| for (n + 1..31 - n) |m| {
        const k = if (m <= 16) 16 * (n - 1) + m - 1 else 16 * (29 - m) + n - 1; // encode_pair
        const imm = @as(u8, @intCast(k)) ^ 143;
        try expectSwap(0xe8, imm, m + 1, n + 1, m + 1);
        try expectHalt(error.StackUnderflow, 0xe8, imm, .AMSTERDAM, 3, m);
    };
}

test "EIP-8024: forbidden immediates, older forks, low gas and a full stack halt" {
    for ([_]u8{ 0xe6, 0xe7, 0xe8 }, [_]u8{ 0x5b, 0x5b, 0x52 }) |op, first| {
        for (first..0x80) |imm| try expectHalt(error.InvalidOpcode, op, @intCast(imm), .AMSTERDAM, 3, 236);
        try expectHalt(error.InvalidOpcode, op, 0x80, .OSAKA, 3, 236);
        try expectHalt(error.OutOfGas, op, 0x80, .AMSTERDAM, 2, 236);
    }
    try expectHalt(error.StackOverflow, 0xe6, 0x80, .AMSTERDAM, 3, 1024);
}

test "EIP-8024: seeded mixed traces preserve full-width stack, PC and gas" {
    for (0..32) |trial| try checkMixedTrace(0x8024_0000 + trial);
}

fn checkMixedTrace(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const steps = 96;
    const gas = steps * 3;
    var code: [2 * steps]u8 = undefined;
    var ops: [steps]struct { op: u8, n: usize, m: usize } = undefined;
    // Choose semantic offsets first. Only the bytecode uses the reference encoders.
    for (&ops, 0..) |*op, i| {
        const opcode = random.intRangeAtMost(u8, 0xe6, 0xe8);
        code[2 * i] = opcode;
        if (opcode == 0xe8) {
            const n = random.intRangeAtMost(usize, 1, 14);
            const m = random.intRangeAtMost(usize, n + 1, 30 - n);
            const k = if (m <= 16) 16 * (n - 1) + m - 1 else 16 * (29 - m) + n - 1;
            code[2 * i + 1] = @as(u8, @intCast(k)) ^ 143;
            op.* = .{ .op = opcode, .n = n, .m = m };
        } else {
            const n = random.intRangeAtMost(usize, 17, 235);
            code[2 * i + 1] = @intCast((n + 111) % 256);
            op.* = .{ .op = opcode, .n = n, .m = 0 };
        }
    }

    var evm: Evm = undefined;
    try evm.init(testing.allocator, null, .AMSTERDAM, null, primitives.ZERO_ADDRESS, 0, null);
    defer evm.deinit();
    try evm.initTransactionState(null);
    const to = Address.fromU256(0x2222);
    var frame = try Frame.init(testing.allocator, &code, gas, to, to, 0, &.{}, @ptrCast(&evm), .AMSTERDAM, false);
    defer frame.deinit();
    var model: [1024]u256 = undefined;
    var len = random.intRangeAtMost(usize, 236, model.len - steps);
    for (model[0..len]) |*word| {
        word.* = random.int(u256);
        try frame.pushStack(word.*);
    }

    for (ops, 1..) |op, step| {
        errdefer std.debug.print("EIP-8024 seed 0x{x}, step {d}\n", .{ seed, step });
        const top = len - 1;
        if (op.op == 0xe6) {
            model[len] = model[len - op.n];
            len += 1;
        } else {
            std.mem.swap(u256, &model[top - op.n], &model[top - op.m]);
        }
        try frame.step();
        try testing.expectEqual(@as(u32, @intCast(2 * step)), frame.pc);
        try testing.expectEqual(@as(i64, @intCast(gas - 3 * step)), frame.gas_remaining);
        try testing.expectEqualSlices(u256, model[0..len], frame.stack.items);
    }
}
