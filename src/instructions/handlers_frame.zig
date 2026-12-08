//! EIP-8141 Frame Transaction opcode handlers for Guillotine Mini.
//! Compact single-dispatch implementation keeping `guillotine_mini_core.wasm`
//! well within its strict byte budget.

const std = @import("std");
const HandlerConfig = @import("frame_interface.zig").HandlerConfig;
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const FrameTxState = @import("../frame_tx_state.zig").FrameTxState;
const u256_math = @import("../u256_math.zig");

pub fn Handlers(FrameType: type) type {
    return HandlersWithConfig(FrameType, .{});
}

pub fn HandlersWithConfig(FrameType: type, comptime config: HandlerConfig) type {
    return struct {
        inline fn charge(frame: *FrameType, amount: u64) FrameType.EvmError!void {
            if (config.charge_gas) try frame.consumeGas(amount);
        }

        pub fn exec(frame: *FrameType, op: u8) FrameType.EvmError!void {
            const evm = frame.getEvm();
            if (comptime !@hasField(@TypeOf(evm.*), "frame_tx")) return error.InvalidOpcode;
            const frame_tx: *FrameTxState = evm.frame_tx orelse return error.InvalidOpcode;

            if (op == 0xAA) {
                const offset = try frame.popStack();
                const length = try frame.popStack();
                const scope_word = try frame.popStack();
                if (scope_word > 2) return error.InvalidOpcode;
                const range = try frame.memoryRange(offset, length);
                try charge(frame, frame.memoryRangeCost(range));
                if (range) |r| {
                    try frame.expandMemory(r.end);
                    frame.output = try frame.readMemoryAlloc(frame.allocator, r);
                } else {
                    frame.output = &.{};
                }
                try frame_tx.applyApprove(@intCast(scope_word), frame.address, frame.call_depth);
                frame.stopped = true;
                return;
            }

            const base_gas = if (op == 0xB0 or op == 0xB1 or op == 0xB5)
                GasConstants.GasQuickStep
            else
                GasConstants.GasFastestStep;
            try charge(frame, base_gas);
            const a = try frame.popStack();

            switch (op) {
                0xB0 => try frame.pushStack(frame_tx.readTxParam(a)),
                0xB1 => try frame.pushStack(frame_tx.readTxParamSize(a)),
                0xB5 => try frame.pushStack(frame_tx.readFrameParam(a, try frame.popStack())),
                0xB3 => {
                    const offset = try frame.popStack();
                    const data = frame_tx.readFrameData(a);
                    var word: u256 = 0;
                    if (offset < data.len) {
                        const off: usize = @intCast(offset);
                        var buf = @as([32]u8, @splat(0));
                        const avail = @min(32, data.len - off);
                        @memcpy(buf[0..avail], data[off .. off + avail]);
                        word = u256_math.readBe(&buf);
                    }
                    try frame.pushStack(word);
                },
                0xB2, 0xB4 => {
                    const dest_offset = try frame.popStack();
                    const src_offset = try frame.popStack();
                    const length = try frame.popStack();
                    var param_word: [32]u8 = undefined;
                    const src: []const u8 = if (op == 0xB2) blk: {
                        u256_math.writeBe(&param_word, frame_tx.readTxParam(a));
                        break :blk &param_word;
                    } else frame_tx.readFrameData(a);
                    const range = try frame.memoryRange(dest_offset, length);
                    const len_u32: u32 = if (range) |r| r.len else 0;
                    const words: u64 = (@as(u64, len_u32) + 31) / 32;
                    try charge(frame, words * GasConstants.CopyGas +| frame.memoryRangeCost(range));
                    if (range) |r| try frame.copyToMemory(r, src, src_offset);
                },
                else => return error.InvalidOpcode,
            }
            frame.pc += 1;
        }

        pub fn approve(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xAA);
        }
        pub fn txparamload(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB0);
        }
        pub fn txparamsize(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB1);
        }
        pub fn txparamcopy(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB2);
        }
        pub fn framedataload(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB3);
        }
        pub fn framedatacopy(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB4);
        }
        pub fn frameparam(frame: *FrameType) FrameType.EvmError!void {
            return exec(frame, 0xB5);
        }
    };
}

test "EIP-8141 frame opcodes execute APPROVE, TXPARAM*, FRAMEDATA*, and reject invalid contexts" {
    const testing = std.testing;
    const Evm = @import("../evm.zig").Evm(.{});
    const frame_tx_mod = @import("../frame_tx_state.zig");
    const Address = primitives.Address.Address;

    const sender = Address.fromU256(0x1111);
    const sponsor = Address.fromU256(0x5555);
    const target = Address.fromU256(0x2222);

    var vm: Evm = undefined;
    try vm.init(testing.allocator, null, .OSAKA, null, sender, 0, null);
    defer vm.deinit();

    // Without an active frame_tx, 0xB0 (TXPARAMLOAD) and 0xAA (APPROVE) must fail as InvalidOpcode.
    try vm.code.put(sender, &.{ 0x5f, 0xb0, 0x00 });
    try vm.initTransactionState(null);
    const no_ctx = vm.inner_call(.{ .call = .{
        .caller = sender,
        .to = sender,
        .value = 0,
        .input = &.{},
        .gas = 50_000,
    } });
    try testing.expect(!no_ctx.success);

    const frames = [_]frame_tx_mod.TxFrame{
        .{ .mode = .verify, .target = sender, .gas_limit = 100_000, .data = "secret-pq-sig" },
        .{ .mode = .verify, .target = sponsor, .gas_limit = 100_000, .data = "sponsor-auth" },
        .{ .mode = .sender, .target = target, .gas_limit = 50_000, .data = "hello-frame" },
    };
    var statuses = [_]u8{ 0, 0, 0 };
    var ftx = frame_tx_mod.FrameTxState{
        .sender = sender,
        .nonce_key = 7,
        .nonce_seq = 42,
        .frames = &frames,
        .frame_statuses = &statuses,
    };

    // Frame 0 (VERIFY, sender): TXPARAMCOPY(0x01) -> keyedNonce in memory, then APPROVE(0, 32, 0).
    const approve_code = [_]u8{
        // TXPARAMCOPY(param=0x01, dest=0, src=0, len=32): stack bottom->top [len, src, dest, param]
        0x60, 32,   0x5f, 0x5f, 0x60, 0x01, 0xb2,
        // APPROVE(scope=0, len=32, off=0): stack bottom->top [scope, len, off]
        0x5f, 0x60, 32,   0x5f, 0xaa,
    };
    try vm.code.put(sender, &approve_code);
    try vm.initTransactionState(null);
    vm.frame_tx = &ftx;
    const r0 = vm.inner_call(.{ .call = .{
        .caller = sender,
        .to = sender,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    try testing.expect(r0.success);
    try testing.expect(ftx.execution_approved);
    try testing.expect(!ftx.payment_approved);
    try testing.expectEqual(@as(usize, 32), r0.output.len);
    const out_nonce = std.mem.readInt(u256, r0.output[0..32], .big);
    try testing.expectEqual((@as(u256, 7) << 64) | 42, out_nonce);

    // Invalid scope (3) must fail cleanly without mutating state.
    const bad_scope_code = [_]u8{ 0x60, 3, 0x5f, 0x5f, 0xaa };
    try vm.code.put(sender, &bad_scope_code);
    const r_bad = vm.inner_call(.{ .call = .{
        .caller = sender,
        .to = sender,
        .value = 0,
        .input = &.{},
        .gas = 50_000,
    } });
    try testing.expect(!r_bad.success);

    // Frame 2 (SENDER): VERIFY frame 0 calldata is masked (FRAMEDATALOAD returns 0),
    // while frame 2's own data and FRAMEPARAM(1, 1) (sponsor target) are visible.
    ftx.current_frame_index = 2;
    ftx.approved_in_current_frame = false;
    const inspect_code = [_]u8{
        // FRAMEDATALOAD(frame=0, off=0) -> expect 0 (masked VERIFY data), MSTORE at 0
        0x5f, 0x5f, 0xb3, 0x5f, 0x52,
        // FRAMEPARAM(frame=1, field=1) -> sponsor address, MSTORE at 32
        0x60, 1,    0x60, 1,    0xb5,
        0x60, 32,   0x52,
        // FRAMEDATACOPY(frame=2, dest=64, src=0, len=11) -> "hello-frame"
        0x60, 11,
        0x5f, 0x60, 64,   0x60, 2,
        0xb4,
        // TXPARAMSIZE(0x0b) -> 0, TXPARAMSIZE(0x09) -> 32 -> add and store at 96
        0x60, 0x0b, 0xb1, 0x60,
        0x09, 0xb1, 0x01, 0x60, 96,
        0x52,
        // RETURN(0, 128)
        0x60, 128,  0x5f, 0xf3,
    };
    try vm.code.put(target, &inspect_code);
    const r2 = vm.inner_call(.{ .call = .{
        .caller = sender,
        .to = target,
        .value = 0,
        .input = &.{},
        .gas = 100_000,
    } });
    try testing.expect(r2.success);
    try testing.expectEqual(@as(usize, 128), r2.output.len);
    try testing.expectEqual(@as(u256, 0), std.mem.readInt(u256, r2.output[0..32], .big));
    try testing.expectEqual(@as(u256, 0x5555), std.mem.readInt(u256, r2.output[32..64], .big));
    try testing.expectEqualStrings("hello-frame", r2.output[64..75]);
    try testing.expectEqual(@as(u256, 32), std.mem.readInt(u256, r2.output[96..128], .big));
}
