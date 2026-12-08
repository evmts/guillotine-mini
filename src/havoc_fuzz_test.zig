//! Havoc fuzzing of the interpreter under allocation failure and under threads.
//!
//! Two campaigns over generated EVM programs (pushes, a curated opcode mix and raw bytes):
//!
//! 1. Allocation failure: every program runs once on the testing allocator to record an
//!    oracle digest. It then runs once per allocation index in two modes: sweep (that
//!    allocation and every later one is refused) and one-shot (only that allocation is
//!    refused, so execution continues). A run that saw no induced failure must equal the
//!    oracle. A run that saw one must fail, so an out-of-memory condition can never
//!    surface as a successful result. The testing allocator reports any leak or double
//!    free on every path.
//! 2. Threads: worker threads execute disjoint program stripes on their own `Evm` values
//!    while the main thread computes the same digests sequentially. Any difference means
//!    interpreter state leaked between instances.
//!
//! `HAVOC_FUZZ_SCALE` multiplies the program counts (default 1).
const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("voltaire");
const evm = @import("evm.zig");

const Evm = evm.Evm(.{});
const testing = std.testing;

const caller = primitives.Address.fromU256(0xC0FFEE);
const contract = primitives.Address.fromU256(0xBEEF);
const max_program_len = 96;
const gas_limit: u64 = 60_000;
const oom_programs = 96;
const max_fail_index = 192;
const thread_count = 4;
const programs_per_thread = 512;

/// Opcodes that keep execution going: arithmetic, comparison, hashing, context, memory,
/// storage, transient storage, control flow, DUP/SWAP, LOG, calls, creates and exits.
const curated_ops = [_]u8{
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b,
    0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a,
    0x1b, 0x1c, 0x1d, 0x1e, 0x20, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35,
    0x36, 0x37, 0x38, 0x39, 0x3a, 0x3b, 0x3d, 0x3e, 0x3f, 0x47, 0x50,
    0x51, 0x52, 0x53, 0x54, 0x55, 0x52, 0x55, 0x58, 0x59, 0x5a, 0x5b,
    0x5c, 0x5d, 0x5e, 0x5f, 0x80, 0x81, 0x82, 0x83, 0x90, 0x91, 0x92,
    0xa0, 0xa1, 0xa2, 0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xfa, 0xfd,
};

const Digest = struct {
    success: bool,
    gas_left: u64,
    refund_counter: u64,
    log_count: usize,
    output_hash: u64,
};

/// Allocator that refuses allocation number `fail_index`, and in sweep mode every later
/// one. One-shot mode lets execution continue after a single failure, which is where a
/// swallowed error would otherwise go unnoticed.
const Injector = struct {
    child: std.mem.Allocator,
    fail_index: usize,
    one_shot: bool,
    index: usize = 0,
    induced: bool = false,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *Injector) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Injector = @ptrCast(@alignCast(ctx));
        const index = self.index;
        self.index += 1;
        if (index == self.fail_index or (!self.one_shot and index > self.fail_index)) {
            self.induced = true;
            return null;
        }
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Injector = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *Injector = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Injector = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn scale() usize {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return 1;
    const text = std.testing.environ.getAlloc(std.testing.allocator, "HAVOC_FUZZ_SCALE") catch return 1;
    defer std.testing.allocator.free(text);
    return std.fmt.parseInt(usize, text, 10) catch 1;
}

/// Deterministic program for `seed`. Pushes dominate so most opcodes find operands.
fn generateProgram(seed: u64, buffer: *[max_program_len]u8) []const u8 {
    var prng = std.Random.DefaultPrng.init(seed *% 0x9E3779B97F4A7C15 +% 1);
    const random = prng.random();
    const target = random.intRangeAtMost(usize, 16, max_program_len - 33);
    // Seed the stack so the first opcodes do not underflow.
    @memcpy(buffer[0..8], &[_]u8{ 0x60, 0x01, 0x60, 0x20, 0x60, 0x03, 0x60, 0x40 });
    var len: usize = 8;
    while (len < target) {
        const roll = random.uintLessThan(u8, 100);
        if (roll < 50) {
            const width: usize = switch (random.uintLessThan(u8, 10)) {
                0...6 => 1,
                7, 8 => 2,
                else => 32,
            };
            buffer[len] = 0x5f + @as(u8, @intCast(width));
            random.bytes(buffer[len + 1 ..][0..width]);
            len += 1 + width;
        } else if (roll < 97) {
            buffer[len] = curated_ops[random.uintLessThan(usize, curated_ops.len)];
            len += 1;
        } else {
            buffer[len] = random.int(u8);
            len += 1;
        }
    }
    return buffer[0..len];
}

fn execute(allocator: std.mem.Allocator, code: []const u8) error{OutOfMemory}!Digest {
    var vm: Evm = undefined;
    vm.init(allocator, null, .OSAKA, null, caller, 0, null) catch return error.OutOfMemory;
    defer vm.deinit();
    vm.setBytecode(code);
    const result = vm.call(.{ .call = .{
        .caller = caller,
        .to = contract,
        .value = 0,
        .input = &.{},
        .gas = gas_limit,
    } });
    return .{
        .success = result.success,
        .gas_left = result.gas_left,
        .refund_counter = result.refund_counter,
        .log_count = result.logs.len,
        .output_hash = std.hash.Wyhash.hash(0, result.output),
    };
}

test "havoc OOM: every allocation failure index is leak-free and fails closed" {
    const programs = oom_programs * scale();
    var injected: usize = 0;
    var failed_closed: usize = 0;
    var executions: usize = 0;
    var successful_oracles: usize = 0;
    var divergences: usize = 0;
    var buffer: [max_program_len]u8 = undefined;
    for (0..programs) |seed| {
        const code = generateProgram(seed, &buffer);
        const oracle = try execute(testing.allocator, code);
        executions += 1;
        if (oracle.success) successful_oracles += 1;

        for ([_]bool{ false, true }) |one_shot| {
            var fail_index: usize = 0;
            while (fail_index < max_fail_index) : (fail_index += 1) {
                var injector: Injector = .{
                    .child = testing.allocator,
                    .fail_index = fail_index,
                    .one_shot = one_shot,
                };
                const run = execute(injector.allocator(), code);
                executions += 1;
                if (!injector.induced) {
                    try testing.expectEqual(oracle, try run);
                    break;
                }
                injected += 1;
                const digest = run catch {
                    failed_closed += 1;
                    continue;
                };
                if (!digest.success) {
                    failed_closed += 1;
                } else {
                    // An induced failure must never surface as a successful result, even an equal one.
                    std.debug.print("havoc-oom divergence seed={d} one_shot={} fail_index={d} code={x}\n", .{
                        seed, one_shot, fail_index, code,
                    });
                    std.debug.print("  oracle={any} got={any}\n", .{ oracle, digest });
                    divergences += 1;
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), divergences);
    try testing.expect(injected > programs);
    try testing.expect(failed_closed > 0);
    try testing.expect(successful_oracles > 0);
    std.debug.print(
        "havoc-oom programs={d} executions={d} injected_failures={d} failed_closed={d} successful_oracles={d}\n",
        .{ programs, executions, injected, failed_closed, successful_oracles },
    );
}

const Stripe = struct {
    first_seed: u64,
    digests: []Digest,
    failure: ?anyerror = null,

    fn run(self: *Stripe) void {
        var buffer: [max_program_len]u8 = undefined;
        for (self.digests, 0..) |*digest, offset| {
            const code = generateProgram(self.first_seed + offset, &buffer);
            digest.* = execute(testing.allocator, code) catch |err| {
                self.failure = err;
                return;
            };
        }
    }
};

test "havoc threads: concurrent interpreters match the sequential oracle" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const per_thread = programs_per_thread * scale();
    const first_seed: u64 = 1 << 32;
    const digests = try testing.allocator.alloc(Digest, thread_count * per_thread);
    defer testing.allocator.free(digests);

    var stripes: [thread_count]Stripe = undefined;
    var threads: [thread_count]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |thread| thread.join();
        for (&stripes, &threads, 0..) |*stripe, *thread, index| {
            stripe.* = .{
                .first_seed = first_seed + index * per_thread,
                .digests = digests[index * per_thread ..][0..per_thread],
            };
            thread.* = try std.Thread.spawn(.{}, Stripe.run, .{stripe});
            started += 1;
        }
    }
    for (stripes) |stripe| if (stripe.failure) |err| return err;

    var buffer: [max_program_len]u8 = undefined;
    var successes: usize = 0;
    for (digests, 0..) |digest, offset| {
        const code = generateProgram(first_seed + offset, &buffer);
        try testing.expectEqual(try execute(testing.allocator, code), digest);
        if (digest.success) successes += 1;
    }
    try testing.expect(successes > 0);
    try testing.expect(successes < digests.len);
    std.debug.print("havoc-threads threads={d} programs={d} mismatches=0 successful={d}\n", .{
        thread_count,
        digests.len,
        successes,
    });
}

test "regression: a failed allocation inside CREATE fails the transaction instead of the child" {
    // Found by the havoc campaign (seed 8). MSTORE8, then CREATE with three zero bytes of
    // init code. A refused allocation in the child frame used to surface as a failed CREATE
    // while the parent ran on, so the call succeeded with 430 gas left instead of 27,942.
    const code = [_]u8{
        0x60, 0x01, 0x60, 0x20, 0x60, 0x03, 0x60, 0x40, 0x7f, 0x11, 0xbf, 0xd5, 0x57, 0x9c,
        0x33, 0x75, 0x20, 0x68, 0x17, 0xe0, 0x02, 0x34, 0x64, 0x98, 0xa4, 0x50, 0x81, 0x27,
        0xfa, 0x2b, 0xfa, 0xd4, 0xd3, 0x6f, 0x95, 0xa4, 0x3e, 0x8f, 0x74, 0x97, 0x59, 0x14,
        0x60, 0xc0, 0x53, 0x60, 0xa6, 0x5f, 0xf0, 0x60, 0x72, 0x6c, 0x39, 0x60, 0x2c, 0x0a,
        0x32,
    };
    var counter: Injector = .{ .child = testing.allocator, .fail_index = std.math.maxInt(usize), .one_shot = true };
    const oracle = try execute(counter.allocator(), &code);
    try testing.expect(!counter.induced);
    try testing.expect(oracle.success);
    try testing.expectEqual(@as(u64, 27942), oracle.gas_left);
    try testing.expect(counter.index > 0);

    // Cover every allocation reached by the successful CREATE path, even if
    // standard library allocator changes move individual allocation indices.
    for (0..counter.index) |fail_index| {
        var injector: Injector = .{ .child = testing.allocator, .fail_index = fail_index, .one_shot = true };
        const run = execute(injector.allocator(), &code);
        try testing.expect(injector.induced);
        const digest = run catch continue;
        try testing.expect(!digest.success);
    }
}
