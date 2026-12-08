const inspector_mod = @import("inspector.zig");
const trace = @import("trace.zig");
/// Frame implementation for tracing
/// This mirrors the architecture of frame/frame.zig but simplified for validation
const std = @import("std");
const log = @import("logger.zig");
const primitives = @import("voltaire");
const GasConstants = primitives.GasConstants;
const Address = primitives.Address.Address;
const Hardfork = @import("voltaire").Hardfork;
const opcode_utils = @import("opcode.zig");
const precompiles = @import("precompiles");
const evm_mod = @import("evm.zig");
const EvmConfig = @import("evm_config.zig").EvmConfig;
const Bytecode = @import("bytecode.zig").Bytecode;

const dispatcher_mod = @import("instructions/dispatcher.zig");
const u256_math = @import("u256_math.zig");
const keccak_fast = @import("keccak_fast.zig");
const compiled_code = @import("compiled_code.zig");
const hardfork_hooks = @import("hardfork_hooks.zig");

/// Creates a configured Frame type that matches the given Evm config.
pub fn Frame(comptime config: EvmConfig) type {
    return struct {
        const Self = @This();
        const max_memory_size = @min(config.memory_limit, std.math.maxInt(u32)) & ~@as(u64, 31);
        pub const EvmType = evm_mod.Evm(config);
        pub const EvmError = @import("errors.zig").CallError;

        /// Standard opcode table shared with every Frame instantiation.
        const Dispatcher = dispatcher_mod.Dispatcher(Self);

        stack: std.ArrayList(u256),
        /// Contiguous backing bytes for EVM memory. May be shorter than `memory_size`;
        /// bytes past `memory.items.len` read as zero.
        memory: std.ArrayList(u8),
        memory_size: u32,
        iterations: u32 = 0,
        pc: u32,
        gas_remaining: i64,
        bytecode: Bytecode,
        caller: Address,
        address: Address,
        value: u256,
        calldata: []const u8,
        output: []u8,
        return_data: []const u8,
        stopped: bool,
        reverted: bool,
        evm_ptr: *anyopaque,
        allocator: std.mem.Allocator,
        authorized: ?u256,
        call_depth: u32,
        hardfork: Hardfork,
        is_static: bool,
        frame_id: u64 = 0,
        parent_frame_id: ?u64 = null,
        code_address: Address,
        step_metering: bool = false,
        step_child_gas_spent: u64 = 0,
        step_attempted_gas: u64 = 0,
        step_memory_expansion_gas: u64 = 0,
        /// EIP-8037 (Amsterdam+): gas reserved for state creation (drawn before `gas_remaining`).
        state_gas_reservoir: u64 = 0,
        /// EIP-8037 (Amsterdam+): state gas spilled from `gas_remaining` in this frame/children.
        state_gas_spilled: u64 = 0,
        /// EIP-8037 (Amsterdam+): net state gas charged in this frame and committed children.
        state_gas_used: i64 = 0,

        /// Initialize a new frame for bytecode execution
        ///
        /// Creates a new execution frame with the given parameters. Performs bytecode analysis
        /// to identify valid jump destinations (JUMPDEST opcodes).
        ///
        /// Parameters:
        ///   - allocator: Memory allocator for frame resources
        ///   - bytecode_raw: Raw bytecode to execute
        ///   - gas: Initial gas available for execution (signed for gas refunds)
        ///   - caller: Address that initiated this call
        ///   - address: Address being executed (contract address)
        ///   - value: Wei value transferred with this call
        ///   - calldata: Input data for the call
        ///   - evm_ptr: Opaque pointer to parent Evm instance
        ///   - hardfork: Active hardfork for gas metering and feature flags
        ///   - is_static: Whether this is a static call (no state modifications allowed)
        ///
        /// Returns: Initialized Frame instance
        ///
        /// Errors:
        ///   - OutOfMemory: If allocation fails for stack, memory, or bytecode analysis
        pub fn init(
            allocator: std.mem.Allocator,
            bytecode_raw: []const u8,
            gas: i64,
            caller: Address,
            address: Address,
            value: u256,
            calldata: []const u8,
            evm_ptr: *anyopaque,
            hardfork: Hardfork,
            is_static: bool,
        ) !Self {
            var self = try initLazy(allocator, bytecode_raw, gas, caller, address, value, calldata, evm_ptr, hardfork, is_static);
            errdefer self.deinit();
            try self.bytecode.ensureAnalyzed();
            return self;
        }

        /// Fast frame initialization that defers JUMPDEST bitset analysis until
        /// an un-compiled fallback path actually needs it.
        pub fn initLazy(
            allocator: std.mem.Allocator,
            bytecode_raw: []const u8,
            gas: i64,
            caller: Address,
            address: Address,
            value: u256,
            calldata: []const u8,
            evm_ptr: *anyopaque,
            hardfork: Hardfork,
            is_static: bool,
        ) !Self {
            var stack: std.ArrayList(u256) = .empty;
            try stack.ensureTotalCapacity(allocator, @min(config.stack_size, 32));
            errdefer stack.deinit(allocator);
            return initWithBuffers(allocator, stack, .empty, bytecode_raw, gas, caller, address, value, calldata, evm_ptr, hardfork, is_static);
        }

        /// Initialize a frame using caller-provided (pooled) stack and memory buffers.
        pub fn initWithBuffers(
            allocator: std.mem.Allocator,
            stack: std.ArrayList(u256),
            memory: std.ArrayList(u8),
            bytecode_raw: []const u8,
            gas: i64,
            caller: Address,
            address: Address,
            value: u256,
            calldata: []const u8,
            evm_ptr: *anyopaque,
            hardfork: Hardfork,
            is_static: bool,
        ) Self {
            return Self{
                .stack = stack,
                .memory = memory,
                .memory_size = 0,
                .pc = 0,
                .gas_remaining = gas,
                .bytecode = Bytecode.initLazy(allocator, bytecode_raw),
                .caller = caller,
                .address = address,
                .code_address = address,
                .value = value,
                .calldata = calldata,
                .output = &[_]u8{},
                .return_data = &[_]u8{},
                .stopped = false,
                .reverted = false,
                .evm_ptr = evm_ptr,
                .allocator = allocator,
                .authorized = null,
                .call_depth = 0,
                .hardfork = hardfork,
                .is_static = is_static,
            };
        }

        /// Clean up resources
        pub fn deinit(self: *Self) void {
            // Free output if it was heap-allocated (e.g. by RETURN/REVERT handlers).
            // When using an arena allocator this is harmless (arena frees everything at once).
            if (self.output.len > 0) {
                self.allocator.free(self.output);
            }
            self.stack.deinit(self.allocator);
            self.memory.deinit(self.allocator);
            self.bytecode.deinit();
        }

        /// Get the Evm instance matching this Frame's config
        ///
        /// Retrieves a typed pointer to the parent EVM instance from the opaque pointer.
        /// This is a helper for instruction handlers that need to access EVM state
        /// (storage, balances, nested calls, etc.).
        ///
        /// Returns: Typed pointer to parent Evm instance with matching config
        pub fn getEvm(self: *Self) *evm_mod.Evm(config) {
            return @ptrCast(@alignCast(self.evm_ptr));
        }

        /// Push value onto stack
        pub fn pushStack(self: *Self, value: u256) EvmError!void {
            if (self.stack.items.len >= config.stack_size) {
                return error.StackOverflow;
            }
            try self.stack.append(self.allocator, value);
        }

        /// Pop value from stack
        pub fn popStack(self: *Self) EvmError!u256 {
            if (self.stack.items.len == 0) {
                return error.StackUnderflow;
            }
            const value = self.stack.items[self.stack.items.len - 1];
            self.stack.items.len -= 1;
            return value;
        }

        /// Peek at the stack item `index_from_top` positions below the top (0 = top).
        pub fn peekStack(self: *const Self, index_from_top: usize) EvmError!u256 {
            if (index_from_top >= self.stack.items.len) {
                return error.StackUnderflow;
            }
            return self.stack.items[self.stack.items.len - 1 - index_from_top];
        }

        /// Overwrite the top stack word in place.
        /// Precondition: the stack is non-empty (callers peek first).
        pub fn setStackTop(self: *Self, value: u256) void {
            std.debug.assert(self.stack.items.len > 0);
            self.stack.items[self.stack.items.len - 1] = value;
        }

        /// Number of 32-byte words covering `bytes`. Never overflows.
        inline fn wordCount(bytes: u64) u64 {
            return bytes / 32 + @intFromBool(bytes % 32 != 0);
        }

        /// Calculate word-aligned memory size for EVM compliance.
        /// Returns OutOfGas when the aligned size does not fit the u32 memory model;
        /// no transaction can pay for 4 GiB of memory, so this is the spec outcome.
        pub inline fn wordAlignedSize(bytes: u64) EvmError!u32 {
            const aligned = std.math.mul(u64, wordCount(bytes), 32) catch return error.OutOfGas;
            return std.math.cast(u32, aligned) orelse error.OutOfGas;
        }

        /// Largest end offset whose word-aligned size fits in `memory_size` (u32).
        pub const max_memory_end: u64 = std.math.maxInt(u32) - 31;

        /// A non-empty memory region `[offset, end)` validated against the u32 memory model.
        pub const MemoryRange = struct {
            offset: u32,
            len: u32,
            end: u64,
        };

        /// Validate a u256 memory region from the stack.
        ///
        /// Returns null when `len == 0`: a zero-length region never expands memory, and its
        /// offset is ignored even when it lies beyond the u32 memory model.
        /// Returns OutOfGas (and burns all gas) when a non-empty region ends past
        /// `max_memory_end`, because its expansion cost exceeds any payable gas.
        pub fn memoryRange(self: *Self, offset: u256, len: u256) EvmError!?MemoryRange {
            if (len == 0) return null;
            // The configured `memory_limit` caps every non-empty region the same way.
            const limit: u64 = @min(max_memory_end, max_memory_size);
            if (offset > limit or len > limit) {
                self.gas_remaining = 0;
                return error.OutOfGas;
            }
            const off: u64 = @intCast(offset);
            const length: u64 = @intCast(len);
            const end = off + length;
            if (end > limit) {
                self.gas_remaining = 0;
                return error.OutOfGas;
            }
            return .{ .offset = @intCast(off), .len = @intCast(length), .end = end };
        }

        /// Expansion cost for an optional range (0 for an empty range).
        pub fn memoryRangeCost(self: *Self, range: ?MemoryRange) u64 {
            const r = range orelse return 0;
            return self.memoryExpansionCost(r.end);
        }

        /// Grow the logical memory size to cover `end` bytes. Call only after charging gas.
        pub fn expandMemory(self: *Self, end: u64) EvmError!void {
            if (end == 0) return;
            const aligned = try wordAlignedSize(end);
            if (aligned > self.memory_size) self.memory_size = aligned;
        }

        /// Grow the backing buffer so `memory.items[0..end]` is addressable, zero-filling new bytes.
        fn ensureMemoryBacking(self: *Self, end: u64) EvmError!void {
            if (end <= self.memory.items.len) return;
            if (end > max_memory_size) return error.OutOfGas;
            return self.growMemoryBytes(@intCast(end));
        }

        /// Write `bytes` to memory at `dest` and grow the logical size to cover them.
        pub fn writeMemorySlice(self: *Self, dest: u32, bytes: []const u8) EvmError!void {
            if (bytes.len == 0) return;
            const end = @as(u64, dest) + @as(u64, bytes.len);
            try self.ensureMemoryBacking(end);
            @memcpy(self.memory.items[dest..][0..bytes.len], bytes);
            try self.expandMemory(end);
        }

        /// Copy `src[src_offset..]` into memory `[range.offset, range.end)`, zero-padding
        /// bytes past the end of `src`. Any `src_offset`, including one past 2^64, is valid.
        pub fn copyToMemory(self: *Self, range: MemoryRange, src: []const u8, src_offset: u256) EvmError!void {
            try self.ensureMemoryBacking(range.end);
            const dst = self.memory.items[range.offset..][0..range.len];
            const available: usize = if (src_offset >= src.len) 0 else @min(dst.len, src.len - @as(usize, @intCast(src_offset)));
            if (available > 0) {
                const start: usize = @intCast(src_offset);
                @memcpy(dst[0..available], src[start..][0..available]);
            }
            @memset(dst[available..], 0);
            try self.expandMemory(range.end);
        }

        /// Read memory `[range.offset, range.end)` into a new buffer; bytes past the backing read as zero.
        pub fn readMemoryAlloc(self: *Self, allocator: std.mem.Allocator, range: MemoryRange) EvmError![]u8 {
            const buf = try allocator.alloc(u8, range.len);
            const backing = self.memory.items;
            const start: usize = range.offset;
            const available: usize = if (start >= backing.len) 0 else @min(buf.len, backing.len - start);
            if (available > 0) @memcpy(buf[0..available], backing[start..][0..available]);
            @memset(buf[available..], 0);
            return buf;
        }

        /// Ensure contiguous memory backing covers `[0, end)` with zero-initialized new bytes.
        pub inline fn ensureMemoryBytes(self: *Self, end: u32) EvmError!void {
            const end_usize: usize = @intCast(end);
            if (end_usize <= self.memory.items.len) return;
            return self.growMemoryBytes(end_usize);
        }

        fn growMemoryBytes(self: *Self, end_usize: usize) EvmError!void {
            @branchHint(.cold);
            if (end_usize > max_memory_size) return error.OutOfGas;
            const old_len = self.memory.items.len;
            const aligned_len = (end_usize + 31) & ~@as(usize, 31);
            try self.memory.resize(self.allocator, aligned_len);
            @memset(self.memory.items[old_len..aligned_len], 0);
        }

        /// Read byte from memory
        pub inline fn readMemory(self: *const Self, offset: u32) u8 {
            const idx: usize = @intCast(offset);
            return if (idx < self.memory.items.len) self.memory.items[idx] else 0;
        }

        /// Safe add helper for u32 indices
        inline fn add_u32(a: u32, b: u32) EvmError!u32 {
            return std.math.add(u32, a, b) catch return error.OutOfBounds;
        }

        /// Write byte to memory
        pub inline fn writeMemory(self: *Self, offset: u32, value: u8) EvmError!void {
            const end_u32 = try add_u32(offset, 1);
            try self.ensureMemoryBytes(end_u32);
            self.memory.items[offset] = value;
            // EVM memory expands to word-aligned (32-byte) boundaries
            const word_aligned_size = try wordAlignedSize(@as(u64, end_u32));
            if (word_aligned_size > self.memory_size) self.memory_size = word_aligned_size;
        }

        /// Read a big-endian 32-byte word from memory (zero-padded past backing len)
        pub inline fn readMemoryWord(self: *const Self, offset: u32) EvmError!u256 {
            const end = try add_u32(offset, 32);
            const off_usize: usize = @intCast(offset);
            const end_usize: usize = @intCast(end);
            if (end_usize <= self.memory.items.len) {
                return u256_math.readBe(self.memory.items[off_usize..][0..32]);
            }
            var buf: [32]u8 = @as([32]u8, @splat(0));
            if (off_usize < self.memory.items.len) {
                const avail = self.memory.items.len - off_usize;
                @memcpy(buf[0..avail], self.memory.items[off_usize..][0..avail]);
            }
            return u256_math.readBe(&buf);
        }

        /// Write a big-endian 32-byte word to memory
        pub inline fn writeMemoryWord(self: *Self, offset: u32, value: u256) EvmError!void {
            const end = try add_u32(offset, 32);
            try self.ensureMemoryBytes(end);
            u256_math.writeBe(self.memory.items[@intCast(offset)..][0..32], value);
            const word_aligned_size = try wordAlignedSize(@as(u64, end));
            if (word_aligned_size > self.memory_size) self.memory_size = word_aligned_size;
        }

        /// Return a zero-copy slice of memory `[offset, offset + len)` (growing zero-filled backing if needed)
        pub inline fn readMemorySlice(self: *Self, offset: u32, len: u32) EvmError![]const u8 {
            if (len == 0) return &[_]u8{};
            const end = try add_u32(offset, len);
            try self.ensureMemoryBytes(end);
            return self.memory.items[@intCast(offset)..@intCast(end)];
        }

        /// Copy `dest.len` bytes from memory starting at `offset`, zero-padding past backing length
        pub inline fn copyFromMemory(self: *const Self, dest: []u8, offset: u32) EvmError!void {
            if (dest.len == 0) return;
            _ = try add_u32(offset, @intCast(dest.len));
            const off_usize: usize = @intCast(offset);
            if (off_usize >= self.memory.items.len) {
                @memset(dest, 0);
                return;
            }
            const avail = @min(dest.len, self.memory.items.len - off_usize);
            @memcpy(dest[0..avail], self.memory.items[off_usize .. off_usize + avail]);
            if (avail < dest.len) {
                @memset(dest[avail..], 0);
            }
        }

        /// Copy `len` bytes from `src[src_off..]` into memory at `dest_off`, zero-padding beyond `src.len`
        pub inline fn writeMemoryZeroPadded(self: *Self, dest_off: u32, src: []const u8, src_off: u64, len: u32) EvmError!void {
            if (len == 0) return;
            const end = try add_u32(dest_off, len);
            try self.ensureMemoryBytes(end);
            const dst = self.memory.items[@intCast(dest_off)..@intCast(end)];
            if (src_off < src.len) {
                const start: usize = @intCast(src_off);
                const avail = @min(@as(usize, @intCast(len)), src.len - start);
                @memcpy(dst[0..avail], src[start .. start + avail]);
                if (avail < dst.len) {
                    @memset(dst[avail..], 0);
                }
            } else {
                @memset(dst, 0);
            }
            const word_aligned_size = try wordAlignedSize(@as(u64, end));
            if (word_aligned_size > self.memory_size) self.memory_size = word_aligned_size;
        }

        /// Copy `len` bytes within memory (handles overlapping regions with zero heap allocations)
        pub inline fn copyMemory(self: *Self, dest: u32, src: u32, len: u32) EvmError!void {
            if (len == 0) return;
            const dest_end = try add_u32(dest, len);
            const src_end = try add_u32(src, len);
            const max_end = @max(dest_end, src_end);
            try self.ensureMemoryBytes(max_end);
            const dst_slice = self.memory.items[@intCast(dest)..@intCast(dest_end)];
            const src_slice = self.memory.items[@intCast(src)..@intCast(src_end)];
            if (dest <= src) {
                std.mem.copyForwards(u8, dst_slice, src_slice);
            } else {
                std.mem.copyBackwards(u8, dst_slice, src_slice);
            }
            const word_aligned_size = try wordAlignedSize(@as(u64, max_end));
            if (word_aligned_size > self.memory_size) self.memory_size = word_aligned_size;
        }

        /// Get current opcode
        pub fn getCurrentOpcode(self: *const Self) ?u8 {
            return self.bytecode.getOpcode(self.pc);
        }

        /// Read immediate data for PUSH operations
        pub fn readImmediate(self: *const Self, size: u8) ?u256 {
            return self.bytecode.readImmediate(self.pc, size);
        }

        /// ----------------------------------- GAS ---------------------------------- ///
        /// Consume gas
        pub fn consumeGas(self: *Self, amount: u64) EvmError!void {
            if (self.step_metering) {
                @branchHint(.unlikely);
                self.step_attempted_gas +|= amount;
            }
            // Check if amount is too large to fit in i64 or exceeds remaining gas
            if (amount > std.math.maxInt(i64) or self.gas_remaining < @as(i64, @intCast(amount))) {
                self.gas_remaining = 0;
                return error.OutOfGas;
            }
            self.gas_remaining -= @intCast(amount);
        }

        /// Charge EIP-8037 state gas (Amsterdam+): draws from `state_gas_reservoir` first,
        /// spilling any remainder into `gas_remaining`. Fails with `OutOfGas` if regular
        /// gas cannot cover the spill.
        pub fn chargeStateGas(self: *Self, amount: u64) EvmError!void {
            if (amount == 0) return;
            const from_reservoir = @min(self.state_gas_reservoir, amount);
            const from_gas_left = amount - from_reservoir;
            if (self.step_metering and from_gas_left > 0) {
                @branchHint(.unlikely);
                self.step_attempted_gas +|= from_gas_left;
            }
            if (from_gas_left > std.math.maxInt(i64) or self.gas_remaining < @as(i64, @intCast(from_gas_left))) {
                self.gas_remaining = 0;
                return error.OutOfGas;
            }
            self.state_gas_reservoir -= from_reservoir;
            self.gas_remaining -= @intCast(from_gas_left);
            self.state_gas_spilled +|= from_gas_left;
            self.state_gas_used +|= @as(i64, @intCast(@min(amount, std.math.maxInt(i64))));
        }

        /// Refund EIP-8037 state gas in LIFO source order: refill `state_gas_spilled` back
        /// into `gas_remaining` first, then credit any remainder to `state_gas_reservoir`.
        pub fn refundStateGas(self: *Self, amount: u64) void {
            if (amount == 0) return;
            const to_gas_left = @min(self.state_gas_spilled, amount);
            const to_reservoir = amount - to_gas_left;
            self.state_gas_spilled -= to_gas_left;
            self.gas_remaining +|= @as(i64, @intCast(@min(to_gas_left, std.math.maxInt(i64))));
            self.state_gas_reservoir +|= to_reservoir;
            self.state_gas_used -|= @as(i64, @intCast(@min(amount, std.math.maxInt(i64))));
        }

        /// Commit a succeeded child frame's EIP-8037 state gas accounting into this parent frame,
        /// discharging any child restoration advance against this frame's spilled state gas.
        pub fn mergeChildStateGas(self: *Self, child_reservoir: u64, child_spilled: u64, child_used: i64) void {
            self.state_gas_reservoir = child_reservoir;
            self.state_gas_spilled +|= child_spilled;
            self.state_gas_used +|= child_used;
            if (child_used < 0) {
                const advance: u64 = @abs(child_used);
                const discharge = @min(@min(self.state_gas_spilled, advance), self.state_gas_reservoir);
                self.state_gas_reservoir -= discharge;
                self.state_gas_spilled -= discharge;
                self.gas_remaining +|= @as(i64, @intCast(@min(discharge, std.math.maxInt(i64))));
            }
        }

        /// Calculate memory expansion cost
        /// The total memory cost for n words is: 3n + n²/512, where a word is 32 bytes.
        pub fn memoryExpansionCost(self: *Self, end_bytes: u64) u64 {
            const cost = self.calculateMemoryExpansionCost(end_bytes);
            if (self.step_metering) {
                @branchHint(.unlikely);
                self.step_memory_expansion_gas +|= cost;
            }
            return cost;
        }

        fn calculateMemoryExpansionCost(self: *const Self, end_bytes: u64) u64 {
            const current_size = @as(u64, self.memory_size);

            if (end_bytes <= current_size) return 0;

            // No artificial size cap: compute the exact Ethereum cost and return
            // maxInt(u64) only when the math genuinely overflows u64. consumeGas
            // rejects anything above maxInt(i64) as OutOfGas. The configured
            // `memory_limit` is enforced by `memoryRange` and the backing growth paths.
            const current_words = wordCount(current_size);
            const new_words = (std.math.add(u64, end_bytes, 31) catch return std.math.maxInt(u64)) / 32;

            // Check for overflow in word * word calculation using saturating multiplication
            // If overflow would occur, return max gas to trigger OutOfGas
            const current_words_squared = std.math.mul(u64, current_words, current_words) catch return std.math.maxInt(u64);
            const new_words_squared = std.math.mul(u64, new_words, new_words) catch return std.math.maxInt(u64);

            // Calculate cost for each size with overflow protection
            const current_linear = std.math.mul(u64, GasConstants.MemoryGas, current_words) catch return std.math.maxInt(u64);
            const current_quadratic = current_words_squared / GasConstants.QuadCoeffDiv;
            const current_cost = std.math.add(u64, current_linear, current_quadratic) catch return std.math.maxInt(u64);

            const new_linear = std.math.mul(u64, GasConstants.MemoryGas, new_words) catch return std.math.maxInt(u64);
            const new_quadratic = new_words_squared / GasConstants.QuadCoeffDiv;
            const new_cost = std.math.add(u64, new_linear, new_quadratic) catch return std.math.maxInt(u64);

            return std.math.sub(u64, new_cost, current_cost) catch return std.math.maxInt(u64);
        }

        /// Calculate gas cost for external account operations (EIP-150, EIP-1884, EIP-2929 aware)
        /// Note: This returns 700 for Tangerine Whistle+ (EXTCODESIZE/EXTCODECOPY use this)
        /// BALANCE and EXTCODEHASH have their own gas cost calculations
        pub fn externalAccountGasCost(self: *Self, address: Address) !u64 {
            const evm = self.getEvm();

            if (self.hardfork.isAtLeast(.BERLIN)) {
                // Post-Berlin: Cold/warm access pattern (EIP-2929)
                @branchHint(.likely);
                return try evm.accessAddress(address);
            } else if (self.hardfork.isAtLeast(.TANGERINE_WHISTLE)) {
                // EIP-150 (Tangerine Whistle): EXTCODESIZE/EXTCODECOPY cost 700 gas
                return 700;
            } else {
                // Pre-EIP-150: Lower cost (20 gas)
                return 20;
            }
        }

        /// Calculate SELFDESTRUCT gas cost (EIP-150 aware)
        pub fn selfdestructGasCost(self: *const Self) u64 {
            if (self.hardfork.isBefore(.TANGERINE_WHISTLE)) {
                @branchHint(.cold);
                return 0; // Pre-EIP-150: Free operation
            }
            return GasConstants.SelfdestructGas; // Post-EIP-150: 5000 gas
        }

        /// Calculate SELFDESTRUCT refund (EIP-3529 aware)
        pub fn selfdestructRefund(self: *const Self) u64 {
            if (self.hardfork.isAtLeast(.LONDON)) {
                @branchHint(.likely);
                return 0; // EIP-3529: No refund in London+
            }
            return GasConstants.SelfdestructRefundGas; // Pre-London: 24,000 refund
        }

        /// Calculate CREATE gas cost (EIP-3860 / EIP-8038 aware)
        pub fn createGasCost(self: *const Self, init_code_size: u32) u64 {
            var gas_cost: u64 = hardfork_hooks.GasSchedule.forFork(self.hardfork).create.regular;

            if (self.hardfork.isAtLeast(.SHANGHAI)) {
                @branchHint(.likely);
                const word_count = wordCount(@as(u64, init_code_size));
                gas_cost += word_count * GasConstants.InitcodeWordGas;
            }

            return gas_cost;
        }

        /// Calculate CREATE2 gas cost (EIP-3860 / EIP-8038 aware)
        pub fn create2GasCost(self: *const Self, init_code_size: u32) u64 {
            var gas_cost: u64 = hardfork_hooks.GasSchedule.forFork(self.hardfork).create.regular;

            // Keccak256 hash cost for hashing init_code (per-word only, no base cost)
            // According to the reference implementation, CREATE2 only charges per-word cost
            const init_code_word_count = wordCount(@as(u64, init_code_size));
            gas_cost += init_code_word_count * GasConstants.Keccak256WordGas;

            if (self.hardfork.isAtLeast(.SHANGHAI)) {
                // Additional init code word cost (EIP-3860)
                @branchHint(.likely);
                gas_cost += init_code_word_count * GasConstants.InitcodeWordGas;
            }

            return gas_cost;
        }

        /// ----------------------------------- OPCODES ---------------------------------- ///
        /// Execute a single opcode - delegates to Evm for external ops
        ///
        /// Executes one EVM opcode instruction. Handles all standard EVM opcodes as well as
        /// custom opcode overrides (JavaScript handlers or native Zig handlers configured via EvmConfig).
        ///
        /// Handler priority:
        ///   1. JavaScript custom handlers (if registered via root_c.zig)
        ///   2. Native Zig custom handlers (configured via EvmConfig.opcode_overrides)
        ///   3. Default EVM opcode implementations
        ///
        /// Parameters:
        ///   - opcode: The opcode byte to execute (0x00-0xFF)
        ///
        /// Returns: void
        ///
        /// Errors:
        ///   - OutOfGas: If insufficient gas for operation
        ///   - StackUnderflow: If stack has insufficient items
        ///   - StackOverflow: If stack exceeds the configured size
        ///   - InvalidJumpDestination: If JUMP/JUMPI targets invalid location
        ///   - StaticCallViolation: If state-modifying op in static context
        ///   - InvalidOpcode: If opcode is not recognized
        ///   - Other errors: Depending on specific opcode requirements
        pub fn executeOpcode(self: *Self, opcode: u8) EvmError!void {
            // Check for JavaScript custom opcode handler first
            const js_callbacks = @import("js_callbacks.zig");
            if (js_callbacks.jsOpcodeCallbacksEnabled() and js_callbacks.tryCallJsOpcodeHandler(opcode, @intFromPtr(self))) {
                // JavaScript handler executed successfully
                return;
            }

            // Check for config-based opcode override (native Zig handlers)
            if (comptime config.opcode_overrides.len > 0) {
                const evm = self.getEvm();
                if (evm.getOpcodeOverride(opcode)) |handler_ptr| {
                    // Cast the handler to the correct function type
                    // Handler signature: fn(*Frame) FrameError!void
                    const handler: *const fn (*Self) EvmError!void = @ptrCast(@alignCast(handler_ptr));
                    return handler(self);
                }
            }

            // Standard opcodes: execute fast ops through the shared register loop (zero duplication),
            // and delegate stateful/dynamic ops directly to `Dispatcher.executeSlow` without pushing
            // `executeFastChunk`'s stack frame during recursive CALL/CREATE.
            return self.executeSingleOp(opcode);
        }

        /// Get memory contents as a slice (for tracing)
        pub fn getMemorySlice(self: *Self, allocator: std.mem.Allocator) ![]u8 {
            if (self.memory_size == 0) return &[_]u8{};

            const mem_slice = try allocator.alloc(u8, self.memory_size);
            const copy_len = @min(self.memory.items.len, self.memory_size);
            @memcpy(mem_slice[0..copy_len], self.memory.items[0..copy_len]);
            @memset(mem_slice[copy_len..], 0);
            return mem_slice;
        }

        /// Execute a single step
        pub fn step(self: *Self) EvmError!void {
            if (self.stopped or self.reverted or self.pc >= self.bytecode.len()) {
                return;
            }
            const opcode = self.getCurrentOpcode() orelse return;

            const evm = self.getEvm();
            const tracer = evm.tracer;
            const observer = evm.inspector;
            if (observer == null and (tracer == null or !tracer.?.enabled)) {
                return self.executeOpcode(opcode);
            } else {
                @branchHint(.unlikely);
                return self.stepObserved(evm, tracer, observer, opcode);
            }
        }

        noinline fn stepObserved(self: *Self, evm: *EvmType, tracer: ?*trace.Tracer, observer: ?inspector_mod.Inspector, opcode: u8) EvmError!void {
            const sink = if (observer) |candidate|
                if (candidate.opcode_mask.contains(opcode)) candidate else null
            else
                null;
            if (sink == null and tracer == null) return self.executeOpcode(opcode);

            const capture = if (tracer) |active| active.willCapture() else false;
            const emit_opcode = if (sink) |active| active.vtable.onOpcode != null else false;
            const capture_memory = (capture and tracer.?.config.tracksMemory()) or
                (emit_opcode and sink.?.capture_memory);
            const allocator = self.allocator;
            const memory = if (capture_memory) try self.getMemorySlice(allocator) else null;
            defer if (memory) |bytes| allocator.free(bytes);

            const event: inspector_mod.OpcodeEvent = .{
                .frame_id = self.frame_id,
                .pc = self.pc,
                .op = opcode,
                .op_name = opcode_utils.getOpName(opcode),
                .gas = @intCast(@max(self.gas_remaining, 0)),
                .memory_size = self.memory_size,
                .memory = memory,
                .stack = self.stack.items,
                .return_data = self.return_data,
                .depth = @max(1, evm.frames.items.len),
                .refund = @intCast(@min(evm.gas_refund, std.math.maxInt(i64))),
                .address = self.address,
                .code_address = self.code_address,
            };
            var token: ?usize = null;
            if (tracer) |active| {
                const storage = if (capture and active.config.tracksStorage()) try self.traceStorage(evm) else null;
                defer if (storage) |slots| allocator.free(slots);
                // memSize is the frame's logical memory size, recorded even when
                // memory-byte capture is disabled.
                token = try active.capture(.{
                    .pc = event.pc,
                    .op = opcode,
                    .opName = event.op_name,
                    .gas = event.gas,
                    .gasCost = 0,
                    .memory = event.memory,
                    .memSize = event.memory_size,
                    .stack = event.stack,
                    .returnData = event.return_data,
                    .depth = event.depth,
                    .refund = event.refund,
                    .storage = storage,
                }, false);
            }
            if (emit_opcode) {
                @branchHint(.unlikely);
                sink.?.onOpcode(event);
            }
            self.step_metering = true;
            self.step_attempted_gas = 0;
            self.step_child_gas_spent = 0;
            self.step_memory_expansion_gas = 0;
            const result = self.executeOpcode(opcode);
            self.step_metering = false;

            const gas_after: u64 = @intCast(@max(self.gas_remaining, 0));
            // CALL debits forwarded gas via consumeGas and later credits the unused
            // portion. CREATE's execution and deposit costs are child-only charges.
            const gas_cost = if (self.step_attempted_gas != 0)
                self.step_attempted_gas
            else
                event.gas -| (gas_after +| self.step_child_gas_spent);
            const suspended = if (result) |_| false else |err| err == error.NeedAsyncData;
            const fault: ?[]const u8 = if (result) |_|
                if (self.reverted) inspector_mod.formatErrorName(error.RevertExecution) else null
            else |err| if (suspended) null else inspector_mod.formatErrorName(err);
            if (token) |step_token| {
                if (suspended) {
                    // A suspension is not a fault: the opcode re-executes on resume and
                    // records its own entry then. Drop this one if nothing followed it,
                    // and never stamp an error on it.
                    discardPendingTraceEntry(tracer.?, step_token);
                } else {
                    tracer.?.finishStep(step_token, gas_cost, fault);
                }
            }
            if (sink) |active| {
                @branchHint(.unlikely);
                const end: inspector_mod.OpcodeEndEvent = .{
                    .frame_id = event.frame_id,
                    .pc = event.pc,
                    .op = opcode,
                    .gas_cost = gas_cost,
                    .gas_after = gas_after,
                    .memory_expansion_gas = self.step_memory_expansion_gas,
                    .error_name = fault,
                };
                active.onOpcodeEnd(end);
                if (fault != null) active.onFault(end);
            }
            return result;
        }

        noinline fn traceStorage(self: *Self, evm: *EvmType) EvmError![]trace.StorageEntry {
            var snapshot: std.ArrayList(trace.StorageEntry) = .empty;
            defer snapshot.deinit(self.allocator);
            var slots = evm.storage.trace_slots.keyIterator();
            while (slots.next()) |key| {
                if (!std.mem.eql(u8, &key.address, &self.address.bytes)) continue;
                const value = evm.storage.peek(self.address, key.slot) orelse continue;
                try snapshot.append(self.allocator, .{ .slot = key.slot, .value = value });
            }
            var gap = snapshot.items.len / 2;
            while (gap > 0) : (gap /= 2) {
                var i = gap;
                while (i < snapshot.items.len) : (i += 1) {
                    const cur = snapshot.items[i];
                    var j = i;
                    while (j >= gap and cur.slot < snapshot.items[j - gap].slot) : (j -= gap) {
                        snapshot.items[j] = snapshot.items[j - gap];
                    }
                    snapshot.items[j] = cur;
                }
            }
            return snapshot.toOwnedSlice(self.allocator);
        }

        /// Remove the pending entry for `token` when it is still the newest retained step.
        /// Used when an opcode suspends with `error.NeedAsyncData`: the opcode re-executes on
        /// resume and records its own entry then.
        fn discardPendingTraceEntry(tracer: *trace.Tracer, token: usize) void {
            if (token < tracer.first_retained_step) return;
            const index = token - tracer.first_retained_step;
            if (index + 1 != tracer.entries.items.len) return;
            const entry = tracer.entries.pop().?;
            entry.deinit(tracer.allocator);
        }

        const FastMeta = packed struct(u16) {
            gas: u4 = 0,
            min_stack: u5 = 0,
            grows: bool = false,
            is_fast: bool = false,
            req_hf: u3 = 0, // 1=Byzantium, 2=Constantinople, 4=Shanghai
            _pad: u2 = 0,
        };

        const fast_meta_table: [256]FastMeta = blk: {
            var t = @as([256]FastMeta, @splat(.{}));
            t[0x00] = .{ .is_fast = true }; // STOP
            t[0x01] = .{ .gas = 3, .min_stack = 2, .is_fast = true }; // ADD
            t[0x02] = .{ .gas = 5, .min_stack = 2, .is_fast = true }; // MUL
            t[0x03] = .{ .gas = 3, .min_stack = 2, .is_fast = true }; // SUB
            t[0x04] = .{ .gas = 5, .min_stack = 2, .is_fast = true }; // DIV
            t[0x05] = .{ .gas = 5, .min_stack = 2, .is_fast = true }; // SDIV
            t[0x06] = .{ .gas = 5, .min_stack = 2, .is_fast = true }; // MOD
            t[0x07] = .{ .gas = 5, .min_stack = 2, .is_fast = true }; // SMOD
            t[0x08] = .{ .gas = 8, .min_stack = 3, .is_fast = true }; // ADDMOD
            t[0x09] = .{ .gas = 8, .min_stack = 3, .is_fast = true }; // MULMOD
            t[0x0b] = .{ .gas = 5, .min_stack = 2, .is_fast = true }; // SIGNEXTEND
            for (0x10..0x15) |op| t[op] = .{ .gas = 3, .min_stack = 2, .is_fast = true }; // LT..EQ
            t[0x15] = .{ .gas = 3, .min_stack = 1, .is_fast = true }; // ISZERO
            for (0x16..0x19) |op| t[op] = .{ .gas = 3, .min_stack = 2, .is_fast = true }; // AND..XOR
            t[0x19] = .{ .gas = 3, .min_stack = 1, .is_fast = true }; // NOT
            t[0x1a] = .{ .gas = 3, .min_stack = 2, .is_fast = true }; // BYTE
            for (0x1b..0x1e) |op| t[op] = .{ .gas = 3, .min_stack = 2, .is_fast = true, .req_hf = 2 }; // SHL..SAR
            t[0x30] = .{ .gas = 2, .grows = true, .is_fast = true }; // ADDRESS
            t[0x33] = .{ .gas = 2, .grows = true, .is_fast = true }; // CALLER
            t[0x34] = .{ .gas = 2, .grows = true, .is_fast = true }; // CALLVALUE
            t[0x35] = .{ .gas = 3, .min_stack = 1, .is_fast = true }; // CALLDATALOAD
            t[0x36] = .{ .gas = 2, .grows = true, .is_fast = true }; // CALLDATASIZE
            t[0x38] = .{ .gas = 2, .grows = true, .is_fast = true }; // CODESIZE
            t[0x3d] = .{ .gas = 2, .grows = true, .is_fast = true, .req_hf = 1 }; // RETURNDATASIZE
            t[0x50] = .{ .gas = 2, .min_stack = 1, .is_fast = true }; // POP
            t[0x56] = .{ .gas = 8, .min_stack = 1, .is_fast = true }; // JUMP
            t[0x57] = .{ .gas = 10, .min_stack = 2, .is_fast = true }; // JUMPI
            t[0x58] = .{ .gas = 2, .grows = true, .is_fast = true }; // PC
            t[0x59] = .{ .gas = 2, .grows = true, .is_fast = true }; // MSIZE
            t[0x5a] = .{ .gas = 2, .grows = true, .is_fast = true }; // GAS
            t[0x5b] = .{ .gas = 1, .is_fast = true }; // JUMPDEST
            t[0x5f] = .{ .gas = 2, .grows = true, .is_fast = true, .req_hf = 4 }; // PUSH0
            for (0x60..0x80) |op| t[op] = .{ .gas = 3, .grows = true, .is_fast = true }; // PUSH1..32
            for (0x80..0x90) |op| t[op] = .{ .gas = 3, .min_stack = @intCast(op - 0x7f), .grows = true, .is_fast = true };
            for (0x90..0xa0) |op| t[op] = .{ .gas = 3, .min_stack = @intCast(op - 0x8f + 1), .is_fast = true };
            break :blk t;
        };

        inline fn effectiveStackCap(self: *const Self) usize {
            return @min(self.stack.capacity, config.stack_size);
        }

        inline fn canFastStorage(self: *const Self, evm: *const EvmType) bool {
            return evm.host == null and
                evm.storage.storage_injector == null and
                !evm.async_active and
                (!config.enable_bal_recorder or evm.bal_recorder == null) and
                self.hardfork.isAtLeast(.BERLIN) and
                !hardfork_hooks.supportsAmsterdam(self.hardfork);
        }

        noinline fn failFast(self: *Self, pc: usize, gas: i64, sp: usize, err: EvmError) EvmError {
            @branchHint(.cold);
            self.pc = @intCast(pc);
            self.gas_remaining = gas;
            self.stack.items.len = sp;
            return err;
        }

        noinline fn growStackCold(self: *Self, pc: usize, gas: i64, sp: usize) EvmError!void {
            @branchHint(.cold);
            self.pc = @intCast(pc);
            self.gas_remaining = gas;
            self.stack.items.len = sp;
            if (sp >= config.stack_size) return error.StackOverflow;
            const new_cap = @min(config.stack_size, @max(self.stack.capacity * 2, 128));
            try self.stack.ensureTotalCapacityPrecise(self.allocator, new_cap);
        }

        noinline fn runSlowOp(
            self: *Self,
            raw_pc: u32,
            op: u8,
            gas: *i64,
            sp: *usize,
            stack_ptr: *[*]u256,
            stack_cap: *usize,
        ) EvmError!bool {
            @branchHint(.cold);
            self.pc = raw_pc;
            self.gas_remaining = gas.*;
            self.stack.items.len = sp.*;
            try Dispatcher.executeSlow(self, op);
            if (self.stopped or self.reverted) return true;
            gas.* = self.gas_remaining;
            sp.* = self.stack.items.len;
            stack_ptr.* = self.stack.items.ptr;
            stack_cap.* = self.effectiveStackCap();
            return false;
        }

        noinline fn readPushBytes(code: []const u8, start: usize, n: usize) u256 {
            if (n <= 8 and start + n <= code.len) {
                var v: u64 = 0;
                for (code[start .. start + n]) |b| v = (v << 8) | b;
                return v;
            }
            var buf: [32]u8 = @as([32]u8, @splat(0));
            const avail = if (start < code.len) @min(code.len - start, n) else 0;
            if (avail > 0) @memcpy(buf[32 - n .. 32 - n + avail], code[start .. start + avail]);
            return u256_math.readBe(&buf);
        }

        inline fn isFastSupported(self: *const Self, opcode: u8) bool {
            const m = fast_meta_table[opcode];
            if (!m.is_fast) return false;
            const hf_mask: u3 =
                (@as(u3, @intFromBool(self.hardfork.isAtLeast(.BYZANTIUM)))) |
                (@as(u3, @intFromBool(self.hardfork.isAtLeast(.CONSTANTINOPLE))) << 1) |
                (@as(u3, @intFromBool(self.hardfork.isAtLeast(.SHANGHAI))) << 2);
            return (m.req_hf & hf_mask) == m.req_hf;
        }

        fn executeSingleOp(self: *Self, opcode: u8) EvmError!void {
            if (self.isFastSupported(opcode)) {
                _ = try self.executeFastChunk(null, opcode);
                return;
            }
            return Dispatcher.executeSlow(self, opcode);
        }

        const FastBreak = union(enum) {
            done,
            call_op: u8,
            osr: if (config.enable_compiled_interpreter) struct {
                compiled: *const compiled_code.CompiledCode,
                ip: usize,
            } else void,
        };

        /// Thin trampoline around `executeFastChunk` so recursive CALL/CREATE and OSR
        /// pop `executeFastChunk`'s stack frame before recursing (keeps depth-1024
        /// recursion well within macOS's 8 MiB Debug stack).
        fn executeFast(self: *Self, osr_hash: ?u64) EvmError!void {
            while (true) {
                switch (try self.executeFastChunk(osr_hash, null)) {
                    .done => return,
                    .call_op => |op| {
                        try Dispatcher.executeSlow(self, op);
                        if (self.stopped or self.reverted) return;
                    },
                    .osr => |target| {
                        if (comptime config.enable_compiled_interpreter) {
                            return self.executeCompiledAt(target.compiled, target.ip);
                        }
                        unreachable;
                    },
                }
            }
        }

        /// Compact, table-driven register-pinned interpreter loop.
        /// Used for both full-frame fast execution (`single_op == null`) and single-step
        /// `executeSingleOp` dispatch (`single_op != null`) so fast opcodes are never duplicated.
        noinline fn executeFastChunk(self: *Self, osr_hash: ?u64, single_op: ?u8) EvmError!FastBreak {
            const code = self.bytecode.code;
            const code_len = code.len;
            if (single_op == null and (self.stopped or self.reverted or self.pc >= code_len)) return .done;

            var pc: usize = self.pc;
            var gas: i64 = self.gas_remaining;
            var sp: usize = self.stack.items.len;
            var stack_ptr: [*]u256 = self.stack.items.ptr;
            var stack_cap: usize = self.effectiveStackCap();
            const hf_mask: u3 =
                (@as(u3, @intFromBool(self.hardfork.isAtLeast(.BYZANTIUM)))) |
                (@as(u3, @intFromBool(self.hardfork.isAtLeast(.CONSTANTINOPLE))) << 1) |
                (@as(u3, @intFromBool(self.hardfork.isAtLeast(.SHANGHAI))) << 2);
            const evm = self.getEvm();
            const fast_storage = single_op == null and self.canFastStorage(evm);
            var back_edges: u32 = 0;

            while (single_op != null or pc < code_len) {
                const op = single_op orelse code[pc];
                const m = fast_meta_table[op];
                if (m.is_fast and (m.req_hf & hf_mask) == m.req_hf) {
                    if (op == 0x50 and sp < 1) return self.failFast(pc, gas, sp, error.StackUnderflow);
                    gas -= m.gas;
                    if (gas < 0) {
                        if (self.step_metering) self.step_attempted_gas = m.gas;
                        return self.failFast(pc, 0, sp, error.OutOfGas);
                    }
                    if (sp < m.min_stack) return self.failFast(pc, gas, sp, error.StackUnderflow);
                    if (m.grows and sp >= stack_cap) {
                        try self.growStackCold(pc, gas, sp);
                        stack_ptr = self.stack.items.ptr;
                        stack_cap = self.effectiveStackCap();
                    }
                    switch (op) {
                        0x00 => {
                            self.stopped = true;
                            self.pc = @intCast(pc);
                            self.gas_remaining = gas;
                            self.stack.items.len = sp;
                            return .done;
                        },
                        0x01 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = stack_ptr[sp] +% stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x02 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = stack_ptr[sp] *% stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x03 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = stack_ptr[sp] -% stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x04 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = u256_math.div(stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x05 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = u256_math.sdiv(stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x06 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = u256_math.mod(stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x07 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = u256_math.smod(stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x08 => {
                            sp -= 2;
                            stack_ptr[sp - 1] = u256_math.addmod(stack_ptr[sp + 1], stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x09 => {
                            sp -= 2;
                            stack_ptr[sp - 1] = u256_math.mulmod(stack_ptr[sp + 1], stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x0b => {
                            sp -= 1;
                            stack_ptr[sp - 1] = u256_math.signextend(stack_ptr[sp], stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x10 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = @intFromBool(stack_ptr[sp] < stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x11 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = @intFromBool(stack_ptr[sp] > stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x12 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = @intFromBool(@as(i256, @bitCast(stack_ptr[sp])) < @as(i256, @bitCast(stack_ptr[sp - 1])));
                            pc += 1;
                        },
                        0x13 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = @intFromBool(@as(i256, @bitCast(stack_ptr[sp])) > @as(i256, @bitCast(stack_ptr[sp - 1])));
                            pc += 1;
                        },
                        0x14 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = @intFromBool(stack_ptr[sp] == stack_ptr[sp - 1]);
                            pc += 1;
                        },
                        0x15 => {
                            stack_ptr[sp - 1] = @intFromBool(stack_ptr[sp - 1] == 0);
                            pc += 1;
                        },
                        0x16 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = stack_ptr[sp] & stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x17 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = stack_ptr[sp] | stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x18 => {
                            sp -= 1;
                            stack_ptr[sp - 1] = stack_ptr[sp] ^ stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x19 => {
                            stack_ptr[sp - 1] = ~stack_ptr[sp - 1];
                            pc += 1;
                        },
                        0x1a => {
                            sp -= 1;
                            const idx = stack_ptr[sp];
                            stack_ptr[sp - 1] = if (idx >= 32) 0 else (stack_ptr[sp - 1] >> @intCast(248 - idx * 8)) & 0xff;
                            pc += 1;
                        },
                        0x1b => {
                            sp -= 1;
                            const shift = stack_ptr[sp];
                            stack_ptr[sp - 1] = if (shift >= 256) 0 else stack_ptr[sp - 1] << @intCast(shift);
                            pc += 1;
                        },
                        0x1c => {
                            sp -= 1;
                            const shift = stack_ptr[sp];
                            stack_ptr[sp - 1] = if (shift >= 256) 0 else stack_ptr[sp - 1] >> @intCast(shift);
                            pc += 1;
                        },
                        0x1d => {
                            sp -= 1;
                            const shift = stack_ptr[sp];
                            const val_i: i256 = @bitCast(stack_ptr[sp - 1]);
                            stack_ptr[sp - 1] = if (shift >= 256)
                                (if (val_i < 0) std.math.maxInt(u256) else 0)
                            else
                                @bitCast(val_i >> @intCast(shift));
                            pc += 1;
                        },
                        0x30 => {
                            stack_ptr[sp] = std.mem.readInt(u160, &self.address.bytes, .big);
                            sp += 1;
                            pc += 1;
                        },
                        0x33 => {
                            stack_ptr[sp] = std.mem.readInt(u160, &self.caller.bytes, .big);
                            sp += 1;
                            pc += 1;
                        },
                        0x34 => {
                            stack_ptr[sp] = self.value;
                            sp += 1;
                            pc += 1;
                        },
                        0x35 => {
                            const off = stack_ptr[sp - 1];
                            if (off +| 32 <= self.calldata.len) {
                                const o: usize = @intCast(off);
                                stack_ptr[sp - 1] = u256_math.readBe(self.calldata[o..][0..32]);
                            } else if (off >= self.calldata.len) {
                                stack_ptr[sp - 1] = 0;
                            } else {
                                const o: usize = @intCast(off);
                                var word: [32]u8 = @as([32]u8, @splat(0));
                                const avail = self.calldata.len - o;
                                @memcpy(word[0..avail], self.calldata[o..]);
                                stack_ptr[sp - 1] = u256_math.readBe(&word);
                            }
                            pc += 1;
                        },
                        0x36 => {
                            stack_ptr[sp] = self.calldata.len;
                            sp += 1;
                            pc += 1;
                        },
                        0x38 => {
                            stack_ptr[sp] = code_len;
                            sp += 1;
                            pc += 1;
                        },
                        0x3d => {
                            stack_ptr[sp] = self.return_data.len;
                            sp += 1;
                            pc += 1;
                        },
                        0x50 => {
                            sp -= 1;
                            pc += 1;
                        },
                        0x56, 0x57 => {
                            var take_jump = true;
                            var dest: u256 = undefined;
                            if (op == 0x56) {
                                sp -= 1;
                                dest = stack_ptr[sp];
                            } else {
                                sp -= 2;
                                dest = stack_ptr[sp + 1];
                                take_jump = stack_ptr[sp] != 0;
                            }
                            if (take_jump) {
                                const dest_pc = std.math.cast(u32, dest) orelse
                                    return self.failFast(pc, gas, sp, error.InvalidJumpDestination);
                                if (!self.bytecode.analyzed) try self.bytecode.ensureAnalyzed();
                                if (!self.bytecode.isValidJumpDest(dest_pc))
                                    return self.failFast(pc, gas, sp, error.InvalidJump);
                                if (comptime config.enable_compiled_interpreter) {
                                    if (osr_hash) |h| {
                                        if (dest_pc <= pc) {
                                            back_edges += 1;
                                            if (back_edges >= 4) {
                                                self.pc = dest_pc;
                                                self.gas_remaining = gas;
                                                self.stack.items.len = sp;
                                                const compiled = try evm.code_cache.compileAndInsert(evm.allocator, code, self.hardfork, h);
                                                if (compiled.resolveJumpDest(dest_pc)) |target_ip| {
                                                    return .{ .osr = .{ .compiled = compiled, .ip = target_ip } };
                                                }
                                            }
                                        }
                                    }
                                }
                                pc = dest_pc;
                            } else {
                                pc += 1;
                            }
                        },
                        0x58 => {
                            stack_ptr[sp] = pc;
                            sp += 1;
                            pc += 1;
                        },
                        0x59 => {
                            stack_ptr[sp] = self.memory_size;
                            sp += 1;
                            pc += 1;
                        },
                        0x5a => {
                            stack_ptr[sp] = @intCast(gas);
                            sp += 1;
                            pc += 1;
                        },
                        0x5b => pc += 1,
                        0x5f => {
                            stack_ptr[sp] = 0;
                            sp += 1;
                            pc += 1;
                        },
                        0x60...0x7f => {
                            const n: usize = op - 0x5f;
                            stack_ptr[sp] = if (n == 1 and pc + 1 < code_len)
                                code[pc + 1]
                            else if (n == 2 and pc + 2 < code_len)
                                (@as(u64, code[pc + 1]) << 8) | code[pc + 2]
                            else
                                readPushBytes(code, pc + 1, n);
                            sp += 1;
                            pc += 1 + n;
                        },
                        0x80...0x8f => {
                            const n: usize = op - 0x7f;
                            stack_ptr[sp] = stack_ptr[sp - n];
                            sp += 1;
                            pc += 1;
                        },
                        0x90...0x9f => {
                            const n: usize = op - 0x8f;
                            const top = stack_ptr[sp - 1];
                            stack_ptr[sp - 1] = stack_ptr[sp - 1 - n];
                            stack_ptr[sp - 1 - n] = top;
                            pc += 1;
                        },
                        else => {
                            if (try self.runSlowOp(@intCast(pc), op, &gas, &sp, &stack_ptr, &stack_cap)) return .done;
                            pc = self.pc;
                        },
                    }
                    if (single_op != null) break;
                    continue;
                }

                // Inline hot memory/storage fast paths (in-bounds, warm/cold) before slow Dispatcher.
                if (single_op == null) {
                    if (op == 0x51 and sp >= 1 and gas >= 3) {
                        const off = stack_ptr[sp - 1];
                        if (off <= self.memory.items.len and off + 32 <= self.memory.items.len and off + 32 <= self.memory_size) {
                            gas -= 3;
                            stack_ptr[sp - 1] = u256_math.readBe(self.memory.items[@intCast(off)..][0..32]);
                            pc += 1;
                            continue;
                        }
                    } else if (op == 0x52 and sp >= 2 and gas >= 3) {
                        const off = stack_ptr[sp - 1];
                        if (off <= self.memory.items.len and off + 32 <= self.memory.items.len and off + 32 <= self.memory_size) {
                            gas -= 3;
                            u256_math.writeBe(self.memory.items[@intCast(off)..][0..32], stack_ptr[sp - 2]);
                            sp -= 2;
                            pc += 1;
                            continue;
                        }
                    } else if (op == 0x54 and sp >= 1 and fast_storage and gas >= GasConstants.ColdSloadCost) {
                        const key = evm_mod.StorageKey{ .address = self.address.bytes, .slot = stack_ptr[sp - 1] };
                        const was_warm = try evm.access_list_manager.warmStorageSlot(key);
                        gas -= if (was_warm) GasConstants.WarmStorageReadCost else GasConstants.ColdSloadCost;
                        stack_ptr[sp - 1] = evm.storage.storage.get(key) orelse 0;
                        pc += 1;
                        continue;
                    }
                }

                if (single_op == null) switch (op) {
                    0xf0, 0xf1, 0xf2, 0xf4, 0xf5, 0xfa => {
                        self.pc = @intCast(pc);
                        self.gas_remaining = gas;
                        self.stack.items.len = sp;
                        return .{ .call_op = op };
                    },
                    else => {},
                };
                if (try self.runSlowOp(@intCast(pc), op, &gas, &sp, &stack_ptr, &stack_cap)) return .done;
                pc = self.pc;
                if (single_op != null) break;
            }

            self.pc = @intCast(pc);
            self.gas_remaining = gas;
            self.stack.items.len = sp;
            return .done;
        }

        fn ensureStackCapCold(self: *Self, raw_pc: u32, gas: i64, sp: usize, needed: usize) EvmError!void {
            @branchHint(.cold);
            self.pc = raw_pc;
            self.gas_remaining = gas;
            self.stack.items.len = sp;
            if (needed > config.stack_size) return error.StackOverflow;
            const new_cap = @min(config.stack_size, @max(self.stack.capacity * 2, needed));
            try self.stack.ensureTotalCapacityPrecise(self.allocator, new_cap);
        }

        const CompiledBreak = union(enum) {
            done,
            fallback: u32,
            deopt,
        };

        /// Basic-block fused, superinstruction-accelerated threaded interpreter.
        /// Validates gas and stack bounds once per basic block (`begin_block`) and executes
        /// fused opcodes with zero per-op gas/stack/PC-bounds checks.
        fn executeCompiled(self: *Self, compiled: *const compiled_code.CompiledCode) EvmError!void {
            return self.executeCompiledAt(compiled, 0);
        }

        fn executeCompiledAt(self: *Self, compiled: *const compiled_code.CompiledCode, start_ip: usize) EvmError!void {
            // Snapshot slice headers by value so nested CALLs that evict this CodeCache
            // slot (parking its backing slices in `code_cache.evicted`) cannot alias it.
            const snapshot = compiled.*;
            const code = self.bytecode.code;

            var ip: usize = start_ip;
            while (true) {
                switch (try self.executeCompiledChunk(&snapshot, &ip)) {
                    .done => return,
                    .fallback => |raw_pc| {
                        try self.executeSingleOp(code[raw_pc]);
                        if (self.stopped or self.reverted) return;
                    },
                    .deopt => return self.executeFast(null),
                }
            }
        }

        const MemOpAction = enum { cont, done, deopt };

        const SlowState = struct {
            gas: i64,
            sp: usize,
            stack_ptr: [*]u256,
            stack_cap: usize,
        };

        inline fn spDepth(sp_ptr: [*]u256, stack_base: [*]u256) usize {
            comptime {
                if (@sizeOf(u256) != 32) @compileError("expected 32-byte u256");
            }
            return (@intFromPtr(sp_ptr) - @intFromPtr(stack_base)) >> 5;
        }

        /// Cold path for in-block `MLOAD`/`MSTORE`/`MSTORE8` (and fused memory ops)
        /// when the access falls outside `min(memory.items.len, memory_size)`.
        /// Handles in-place `MSTORE` expansion without leaving `executeCompiledChunk`,
        /// and falls back to `runSlowOp` + exact remaining-block-gas `.deopt` on any
        /// edge case or OOG.
        noinline fn slowMemOp(
            self: *Self,
            inst: compiled_code.Inst,
            op: u8,
            st: *SlowState,
        ) EvmError!MemOpAction {
            @branchHint(.cold);
            const g_after: i64 = inst.b;
            if (op == 0x52 and !self.step_metering) {
                const off = st.stack_ptr[st.sp - 1];
                if (off <= (1 << 26)) {
                    const o: usize = @intCast(off);
                    const end: u64 = @as(u64, o) + 32;
                    if (end <= max_memory_size) {
                        const new_size: u64 = (end + 31) & ~@as(u64, 31);
                        const cw: u64 = self.memory_size >> 5;
                        const nw: u64 = new_size >> 5;
                        const exp_cost: u64 = if (new_size > self.memory_size)
                            (3 * nw + (nw * nw) / 512) - (3 * cw + (cw * cw) / 512)
                        else
                            0;
                        if (exp_cost <= std.math.maxInt(i64) and st.gas >= @as(i64, @intCast(exp_cost))) {
                            st.gas -= @intCast(exp_cost);
                            if (new_size > self.memory.items.len) try self.growMemoryBytes(@intCast(new_size));
                            u256_math.writeBe(self.memory.items[o..][0..32], st.stack_ptr[st.sp - 2]);
                            if (new_size > self.memory_size) self.memory_size = @intCast(new_size);
                            st.sp -= 2;
                            return .cont;
                        }
                    }
                }
            }
            st.gas += g_after + GasConstants.GasFastestStep;
            if (try self.runSlowOp(inst.data, op, &st.gas, &st.sp, &st.stack_ptr, &st.stack_cap)) return .done;
            if (st.gas < g_after) {
                self.pc = inst.data + 1;
                self.gas_remaining = st.gas;
                self.stack.items.len = st.sp;
                return .deopt;
            }
            st.gas -= g_after;
            return .cont;
        }

        const ADDRESS_MASK_U256: u256 = (@as(u256, 1) << 160) - 1;

        /// Executes compiled instructions until frame completion, a `.fallback` opcode
        /// (popping this function's stack frame before nested CALL/CREATE recursion),
        /// or a block-entry guard failure (`.deopt`).
        noinline fn executeCompiledChunk(
            self: *Self,
            compiled: *const compiled_code.CompiledCode,
            ip_ptr: *usize,
        ) EvmError!CompiledBreak {
            comptime {
                if (@sizeOf(compiled_code.Inst) != 8 or @sizeOf(u256) != 32) {
                    @compileError("executeCompiledChunk assumes 8B Inst and 32B u256");
                }
            }
            const ops_base: [*]const compiled_code.Inst = compiled.ops.ptr;
            var pc_ptr: [*]const compiled_code.Inst = ops_base + ip_ptr.*;
            var gas: i64 = self.gas_remaining;
            var stack_base: [*]u256 = self.stack.items.ptr;
            var sp_ptr: [*]u256 = stack_base + self.stack.items.len;
            var stack_cap: usize = self.effectiveStackCap();
            var stack_cap_end: [*]u256 = stack_base + stack_cap;

            sw: switch (pc_ptr[0].op) {
                .begin_block => {
                    const inst = pc_ptr[0];
                    const meta = inst.blockMeta();
                    if (gas < meta.gas or
                        @intFromPtr(sp_ptr) < @intFromPtr(stack_base) + (@as(usize, meta.min_stack) << 5) or
                        @intFromPtr(sp_ptr) + (@as(usize, meta.max_growth) << 5) > @intFromPtr(stack_cap_end))
                    {
                        @branchHint(.unlikely);
                        const depth = spDepth(sp_ptr, stack_base);
                        if (gas < meta.gas or depth < meta.min_stack or depth + meta.max_growth > config.stack_size) {
                            self.pc = inst.data;
                            self.gas_remaining = gas;
                            self.stack.items.len = depth;
                            return .deopt;
                        }
                        try self.ensureStackCapCold(inst.data, gas, depth, depth + meta.max_growth);
                        stack_base = self.stack.items.ptr;
                        sp_ptr = stack_base + depth;
                        stack_cap = self.effectiveStackCap();
                        stack_cap_end = stack_base + stack_cap;
                    }
                    gas -= meta.gas;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .stop => {
                    self.stopped = true;
                    self.pc = pc_ptr[0].data;
                    self.gas_remaining = gas;
                    self.stack.items.len = spDepth(sp_ptr, stack_base);
                    return .done;
                },
                .push0 => {
                    sp_ptr[0] = 0;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_u32 => {
                    sp_ptr[0] = pc_ptr[0].data;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_const => {
                    sp_ptr[0] = compiled.const_pool[pc_ptr[0].data];
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_push => {
                    const inst = pc_ptr[0];
                    sp_ptr[0] = inst.b;
                    sp_ptr[1] = inst.data;
                    sp_ptr += 2;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_dup => {
                    const inst = pc_ptr[0];
                    const n: usize = inst.a;
                    sp_ptr[0] = inst.data;
                    sp_ptr += 1;
                    sp_ptr[0] = (sp_ptr - n)[0];
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_jump => {
                    pc_ptr = ops_base + pc_ptr[0].data;
                    continue :sw .begin_block;
                },
                .push_jumpi => {
                    sp_ptr -= 1;
                    if (sp_ptr[0] != 0) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .iszero_push_jumpi => {
                    sp_ptr -= 1;
                    if (sp_ptr[0] == 0) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .dup_iszero_push_jumpi => {
                    const inst = pc_ptr[0];
                    if ((sp_ptr - inst.a)[0] == 0) {
                        pc_ptr = ops_base + inst.data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .lt_push_jumpi => {
                    sp_ptr -= 2;
                    if (sp_ptr[1] < sp_ptr[0]) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .lt_iszero_push_jumpi => {
                    sp_ptr -= 2;
                    if (sp_ptr[1] >= sp_ptr[0]) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .gt_iszero_push_jumpi => {
                    sp_ptr -= 2;
                    if (sp_ptr[1] <= sp_ptr[0]) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .eq_push_jumpi => {
                    sp_ptr -= 2;
                    if (sp_ptr[1] == sp_ptr[0]) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .eq_iszero_push_jumpi => {
                    sp_ptr -= 2;
                    if (sp_ptr[1] != sp_ptr[0]) {
                        pc_ptr = ops_base + pc_ptr[0].data;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .bad_jump => {
                    const inst = pc_ptr[0];
                    const taken = switch (inst.b) {
                        0 => true,
                        1 => blk: {
                            sp_ptr -= 1;
                            break :blk sp_ptr[0] != 0;
                        },
                        2 => blk: {
                            sp_ptr -= 1;
                            break :blk sp_ptr[0] == 0;
                        },
                        3 => (sp_ptr - inst.a)[0] == 0,
                        4 => blk: {
                            sp_ptr -= 2;
                            break :blk sp_ptr[1] < sp_ptr[0];
                        },
                        5 => blk: {
                            sp_ptr -= 2;
                            break :blk sp_ptr[1] >= sp_ptr[0];
                        },
                        6 => blk: {
                            sp_ptr -= 2;
                            break :blk sp_ptr[1] <= sp_ptr[0];
                        },
                        7 => blk: {
                            sp_ptr -= 2;
                            break :blk sp_ptr[1] == sp_ptr[0];
                        },
                        else => blk: {
                            sp_ptr -= 2;
                            break :blk sp_ptr[1] != sp_ptr[0];
                        },
                    };
                    if (taken) return self.failFast(inst.data, 0, spDepth(sp_ptr, stack_base), error.InvalidJump);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_add => {
                    (sp_ptr - 1)[0] +%= pc_ptr[0].data;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_sub => {
                    (sp_ptr - 1)[0] = @as(u256, pc_ptr[0].data) -% (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_swap1_sub => {
                    (sp_ptr - 1)[0] -%= pc_ptr[0].data;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_mul => {
                    (sp_ptr - 1)[0] *%= pc_ptr[0].data;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_lt => {
                    (sp_ptr - 1)[0] = @intFromBool(@as(u256, pc_ptr[0].data) < (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_swap1_lt => {
                    (sp_ptr - 1)[0] = @intFromBool((sp_ptr - 1)[0] < @as(u256, pc_ptr[0].data));
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_gt => {
                    (sp_ptr - 1)[0] = @intFromBool(@as(u256, pc_ptr[0].data) > (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_swap1_gt => {
                    (sp_ptr - 1)[0] = @intFromBool((sp_ptr - 1)[0] > @as(u256, pc_ptr[0].data));
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_eq => {
                    (sp_ptr - 1)[0] = @intFromBool(@as(u256, pc_ptr[0].data) == (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_and => {
                    (sp_ptr - 1)[0] &= pc_ptr[0].data;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_and_addr => {
                    (sp_ptr - 1)[0] &= ADDRESS_MASK_U256;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_shl => {
                    const shift = pc_ptr[0].data;
                    (sp_ptr - 1)[0] = if (shift >= 256) 0 else (sp_ptr - 1)[0] << @intCast(shift);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_shr => {
                    const shift = pc_ptr[0].data;
                    (sp_ptr - 1)[0] = if (shift >= 256) 0 else (sp_ptr - 1)[0] >> @intCast(shift);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .dup_add => {
                    (sp_ptr - 1)[0] +%= (sp_ptr - pc_ptr[0].a)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .swap1_pop => {
                    (sp_ptr - 2)[0] = (sp_ptr - 1)[0];
                    sp_ptr -= 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .swap2_pop => {
                    (sp_ptr - 3)[0] = (sp_ptr - 1)[0];
                    sp_ptr -= 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .swap1_swap2 => {
                    const a = (sp_ptr - 1)[0];
                    (sp_ptr - 1)[0] = (sp_ptr - 3)[0];
                    (sp_ptr - 3)[0] = (sp_ptr - 2)[0];
                    (sp_ptr - 2)[0] = a;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .swap2_swap1 => {
                    const c = (sp_ptr - 3)[0];
                    (sp_ptr - 3)[0] = (sp_ptr - 1)[0];
                    (sp_ptr - 1)[0] = (sp_ptr - 2)[0];
                    (sp_ptr - 2)[0] = c;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .pop_pop => {
                    sp_ptr -= 2;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .add => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = sp_ptr[0] +% (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mul => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = sp_ptr[0] *% (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .sub => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = sp_ptr[0] -% (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .div => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = u256_math.divInline(sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .sdiv => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = u256_math.sdivInline(sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mod => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = u256_math.modInline(sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .smod => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = u256_math.smod(sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .addmod => {
                    sp_ptr -= 2;
                    (sp_ptr - 1)[0] = u256_math.addmod(sp_ptr[1], sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mulmod => {
                    sp_ptr -= 2;
                    (sp_ptr - 1)[0] = u256_math.mulmod(sp_ptr[1], sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .signextend => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = u256_math.signextend(sp_ptr[0], (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .lt => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = @intFromBool(sp_ptr[0] < (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .gt => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = @intFromBool(sp_ptr[0] > (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .slt => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = @intFromBool(@as(i256, @bitCast(sp_ptr[0])) < @as(i256, @bitCast((sp_ptr - 1)[0])));
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .sgt => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = @intFromBool(@as(i256, @bitCast(sp_ptr[0])) > @as(i256, @bitCast((sp_ptr - 1)[0])));
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .eq => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = @intFromBool(sp_ptr[0] == (sp_ptr - 1)[0]);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .iszero => {
                    (sp_ptr - 1)[0] = @intFromBool((sp_ptr - 1)[0] == 0);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .bit_and => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = sp_ptr[0] & (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .bit_or => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = sp_ptr[0] | (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .bit_xor => {
                    sp_ptr -= 1;
                    (sp_ptr - 1)[0] = sp_ptr[0] ^ (sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .bit_not => {
                    (sp_ptr - 1)[0] = ~(sp_ptr - 1)[0];
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .byte_op => {
                    sp_ptr -= 1;
                    const idx = sp_ptr[0];
                    (sp_ptr - 1)[0] = if (idx >= 32) 0 else ((sp_ptr - 1)[0] >> @intCast(248 - idx * 8)) & 0xff;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .shl => {
                    sp_ptr -= 1;
                    const shift = sp_ptr[0];
                    (sp_ptr - 1)[0] = if (shift >= 256) 0 else (sp_ptr - 1)[0] << @intCast(shift);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .shr => {
                    sp_ptr -= 1;
                    const shift = sp_ptr[0];
                    (sp_ptr - 1)[0] = if (shift >= 256) 0 else (sp_ptr - 1)[0] >> @intCast(shift);
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .sar => {
                    sp_ptr -= 1;
                    const shift = sp_ptr[0];
                    const val_i: i256 = @bitCast((sp_ptr - 1)[0]);
                    (sp_ptr - 1)[0] = if (shift >= 256)
                        (if (val_i < 0) std.math.maxInt(u256) else 0)
                    else
                        @bitCast(val_i >> @intCast(shift));
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .pop => {
                    sp_ptr -= 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .pc_op => {
                    sp_ptr[0] = pc_ptr[0].data;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                inline .dup1, .dup2, .dup3, .dup4, .dup5, .dup6, .dup7, .dup8 => |tag| {
                    const n: usize = @backingInt(tag) - @backingInt(compiled_code.Op.dup1) + 1;
                    sp_ptr[0] = (sp_ptr - n)[0];
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .dup => {
                    const n: usize = pc_ptr[0].a;
                    sp_ptr[0] = (sp_ptr - n)[0];
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                inline .swap1, .swap2, .swap3, .swap4, .swap5, .swap6 => |tag| {
                    const n: usize = @backingInt(tag) - @backingInt(compiled_code.Op.swap1) + 1;
                    const top = (sp_ptr - 1)[0];
                    (sp_ptr - 1)[0] = (sp_ptr - (n + 1))[0];
                    (sp_ptr - (n + 1))[0] = top;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .swap => {
                    const n: usize = pc_ptr[0].a;
                    const top = (sp_ptr - 1)[0];
                    (sp_ptr - 1)[0] = (sp_ptr - 1 - n)[0];
                    (sp_ptr - 1 - n)[0] = top;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .jump => {
                    sp_ptr -= 1;
                    const dest = sp_ptr[0];
                    if (dest > std.math.maxInt(u32)) return self.failFast(pc_ptr[0].data, 0, spDepth(sp_ptr, stack_base), error.InvalidJump);
                    const target_ip = compiled_code.resolveJumpDestSlice(compiled.jumpdests, @intCast(dest)) orelse
                        return self.failFast(pc_ptr[0].data, 0, spDepth(sp_ptr, stack_base), error.InvalidJump);
                    pc_ptr = ops_base + target_ip;
                    continue :sw .begin_block;
                },
                .jumpi => {
                    sp_ptr -= 2;
                    const dest = sp_ptr[1];
                    if (sp_ptr[0] != 0) {
                        if (dest > std.math.maxInt(u32)) return self.failFast(pc_ptr[0].data, 0, spDepth(sp_ptr, stack_base), error.InvalidJump);
                        const target_ip = compiled_code.resolveJumpDestSlice(compiled.jumpdests, @intCast(dest)) orelse
                            return self.failFast(pc_ptr[0].data, 0, spDepth(sp_ptr, stack_base), error.InvalidJump);
                        pc_ptr = ops_base + target_ip;
                        continue :sw .begin_block;
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .address_op => {
                    sp_ptr[0] = std.mem.readInt(u160, &self.address.bytes, .big);
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .caller => {
                    sp_ptr[0] = std.mem.readInt(u160, &self.caller.bytes, .big);
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .callvalue => {
                    sp_ptr[0] = self.value;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .calldatasize => {
                    sp_ptr[0] = self.calldata.len;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .returndatasize => {
                    sp_ptr[0] = self.return_data.len;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .calldataload => {
                    const off = (sp_ptr - 1)[0];
                    if (off +| 32 <= self.calldata.len) {
                        const o: usize = @intCast(off);
                        (sp_ptr - 1)[0] = u256_math.readBe(self.calldata[o..][0..32]);
                    } else if (off >= self.calldata.len) {
                        (sp_ptr - 1)[0] = 0;
                    } else {
                        const o: usize = @intCast(off);
                        var word: [32]u8 = @as([32]u8, @splat(0));
                        const avail = self.calldata.len - o;
                        @memcpy(word[0..avail], self.calldata[o..]);
                        (sp_ptr - 1)[0] = u256_math.readBe(&word);
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .msize => {
                    sp_ptr[0] = self.memory_size;
                    sp_ptr += 1;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mload => {
                    const off = (sp_ptr - 1)[0];
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        (sp_ptr - 1)[0] = u256_math.readBe(self.memory.items[@intCast(off)..][0..32]);
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x51, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mstore => {
                    const off = (sp_ptr - 1)[0];
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        u256_math.writeBe(self.memory.items[@intCast(off)..][0..32], (sp_ptr - 2)[0]);
                        sp_ptr -= 2;
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x52, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mstore8 => {
                    const off = (sp_ptr - 1)[0];
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (off < lim) {
                        self.memory.items[@intCast(off)] = @truncate((sp_ptr - 2)[0]);
                        sp_ptr -= 2;
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x53, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .add_mload => {
                    const off = (sp_ptr - 1)[0] +% (sp_ptr - 2)[0];
                    sp_ptr -= 1;
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        (sp_ptr - 1)[0] = u256_math.readBe(self.memory.items[@intCast(off)..][0..32]);
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    (sp_ptr - 1)[0] = off;
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x51, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .add_mstore => {
                    const off = (sp_ptr - 1)[0] +% (sp_ptr - 2)[0];
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        u256_math.writeBe(self.memory.items[@intCast(off)..][0..32], (sp_ptr - 3)[0]);
                        sp_ptr -= 3;
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    (sp_ptr - 2)[0] = off;
                    sp_ptr -= 1;
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x52, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_mload => {
                    const off: usize = pc_ptr[0].a;
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        sp_ptr[0] = u256_math.readBe(self.memory.items[off..][0..32]);
                        sp_ptr += 1;
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    sp_ptr[0] = off;
                    sp_ptr += 1;
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x51, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .push_mstore => {
                    const off: usize = pc_ptr[0].a;
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        u256_math.writeBe(self.memory.items[off..][0..32], (sp_ptr - 1)[0]);
                        sp_ptr -= 1;
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    sp_ptr[0] = off;
                    sp_ptr += 1;
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x52, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .dup2_mstore => {
                    const off = (sp_ptr - 2)[0];
                    const lim: usize = @min(self.memory.items.len, self.memory_size);
                    if (lim >= 32 and off <= lim - 32) {
                        u256_math.writeBe(self.memory.items[@intCast(off)..][0..32], (sp_ptr - 1)[0]);
                        sp_ptr -= 1;
                        pc_ptr += 1;
                        continue :sw pc_ptr[0].op;
                    }
                    sp_ptr[0] = off;
                    sp_ptr += 1;
                    var st = SlowState{ .gas = gas, .sp = spDepth(sp_ptr, stack_base), .stack_ptr = stack_base, .stack_cap = stack_cap };
                    const act = try self.slowMemOp(pc_ptr[0], 0x52, &st);
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    switch (act) {
                        .cont => {},
                        .done => return .done,
                        .deopt => return .deopt,
                    }
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .mcopy => {
                    const depth = spDepth(sp_ptr, stack_base);
                    if (depth >= 3) {
                        const dst = (sp_ptr - 1)[0];
                        const src = (sp_ptr - 2)[0];
                        const size = (sp_ptr - 3)[0];
                        if (size == 0) {
                            if (gas >= GasConstants.GasFastestStep) {
                                gas -= GasConstants.GasFastestStep;
                                sp_ptr -= 3;
                                pc_ptr += 1;
                                continue :sw pc_ptr[0].op;
                            }
                        } else if (dst <= self.memory.items.len and src <= self.memory.items.len and size <= self.memory.items.len) {
                            const d: usize = @intCast(dst);
                            const s: usize = @intCast(src);
                            const n: usize = @intCast(size);
                            const end = @max(d + n, s + n);
                            if (end <= self.memory.items.len and end <= self.memory_size) {
                                const words: u64 = @intCast((n + 31) >> 5);
                                const cost: i64 = @intCast(GasConstants.GasFastestStep + words * GasConstants.CopyGas);
                                if (gas >= cost) {
                                    gas -= cost;
                                    if (d < s) {
                                        std.mem.copyForwards(u8, self.memory.items[d .. d + n], self.memory.items[s .. s + n]);
                                    } else if (d > s) {
                                        std.mem.copyBackwards(u8, self.memory.items[d .. d + n], self.memory.items[s .. s + n]);
                                    }
                                    sp_ptr -= 3;
                                    pc_ptr += 1;
                                    continue :sw pc_ptr[0].op;
                                }
                            }
                        }
                    }
                    var st = SlowState{ .gas = gas, .sp = depth, .stack_ptr = stack_base, .stack_cap = stack_cap };
                    if (try self.runSlowOp(pc_ptr[0].data, 0x5e, &st.gas, &st.sp, &st.stack_ptr, &st.stack_cap)) return .done;
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .keccak256 => {
                    const depth = spDepth(sp_ptr, stack_base);
                    if (depth >= 2) {
                        const off = (sp_ptr - 1)[0];
                        const size = (sp_ptr - 2)[0];
                        if (size == 0) {
                            if (gas >= GasConstants.Keccak256Gas) {
                                gas -= GasConstants.Keccak256Gas;
                                sp_ptr -= 1;
                                (sp_ptr - 1)[0] = keccak_fast.EMPTY_HASH_WORD;
                                pc_ptr += 1;
                                continue :sw pc_ptr[0].op;
                            }
                        } else {
                            const lim: usize = @min(self.memory.items.len, self.memory_size);
                            if (off <= lim) {
                                const o: usize = @intCast(off);
                                if (size <= lim - o) {
                                    const n: usize = @intCast(size);
                                    const words: u64 = @intCast((n + 31) >> 5);
                                    const cost: i64 = @intCast(GasConstants.Keccak256Gas + words * GasConstants.Keccak256WordGas);
                                    if (gas >= cost) {
                                        gas -= cost;
                                        sp_ptr -= 1;
                                        (sp_ptr - 1)[0] = keccak_fast.keccak256Word(self.memory.items[o .. o + n]);
                                        pc_ptr += 1;
                                        continue :sw pc_ptr[0].op;
                                    }
                                }
                            }
                        }
                    }
                    var st = SlowState{ .gas = gas, .sp = depth, .stack_ptr = stack_base, .stack_cap = stack_cap };
                    if (try self.runSlowOp(pc_ptr[0].data, 0x20, &st.gas, &st.sp, &st.stack_ptr, &st.stack_cap)) return .done;
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .sload => {
                    const depth = spDepth(sp_ptr, stack_base);
                    const evm = self.getEvm();
                    if (depth >= 1 and self.canFastStorage(evm)) {
                        const key = evm_mod.StorageKey{ .address = self.address.bytes, .slot = (sp_ptr - 1)[0] };
                        if (gas >= GasConstants.ColdSloadCost) {
                            const was_warm = try evm.access_list_manager.warmStorageSlot(key);
                            gas -= if (was_warm) GasConstants.WarmStorageReadCost else GasConstants.ColdSloadCost;
                            (sp_ptr - 1)[0] = evm.storage.storage.get(key) orelse 0;
                            pc_ptr += 1;
                            continue :sw pc_ptr[0].op;
                        } else if (gas >= GasConstants.WarmStorageReadCost and evm.access_list_manager.warm_storage_slots.contains(key)) {
                            gas -= GasConstants.WarmStorageReadCost;
                            (sp_ptr - 1)[0] = evm.storage.storage.get(key) orelse 0;
                            pc_ptr += 1;
                            continue :sw pc_ptr[0].op;
                        }
                    }
                    var st = SlowState{ .gas = gas, .sp = depth, .stack_ptr = stack_base, .stack_cap = stack_cap };
                    if (try self.runSlowOp(pc_ptr[0].data, 0x54, &st.gas, &st.sp, &st.stack_ptr, &st.stack_cap)) return .done;
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .sstore => {
                    const depth = spDepth(sp_ptr, stack_base);
                    const evm = self.getEvm();
                    if (!self.is_static and depth >= 2 and self.canFastStorage(evm) and self.hardfork.isAtLeast(.LONDON) and gas > GasConstants.SstoreSentryGas) {
                        const slot = (sp_ptr - 1)[0];
                        const val = (sp_ptr - 2)[0];
                        const key = evm_mod.StorageKey{ .address = self.address.bytes, .slot = slot };
                        const cur = evm.storage.storage.get(key) orelse 0;
                        const orig = evm.storage.original_storage.get(key) orelse cur;
                        const base_cost: i64 = if (cur == val)
                            GasConstants.WarmStorageReadCost
                        else if (orig == cur)
                            (if (orig == 0) GasConstants.SstoreSetGas else GasConstants.SstoreResetGas - GasConstants.ColdSloadCost)
                        else
                            GasConstants.WarmStorageReadCost;
                        const can_pay = if (gas >= GasConstants.SstoreSetGas + GasConstants.ColdSloadCost) blk: {
                            const was_warm = try evm.access_list_manager.warmStorageSlot(key);
                            gas -= base_cost + if (was_warm) @as(i64, 0) else GasConstants.ColdSloadCost;
                            break :blk true;
                        } else blk: {
                            const is_warm = evm.access_list_manager.warm_storage_slots.contains(key);
                            const total = base_cost + if (is_warm) @as(i64, 0) else GasConstants.ColdSloadCost;
                            if (gas < total) break :blk false;
                            if (!is_warm) _ = try evm.access_list_manager.warmStorageSlot(key);
                            gas -= total;
                            break :blk true;
                        };
                        if (can_pay) {
                            if (cur != val) {
                                if (orig != 0 and cur != 0 and val == 0) evm.gas_refund += GasConstants.SstoreRefundGas;
                                if (orig != 0 and cur == 0) evm.gas_refund -= GasConstants.SstoreRefundGas;
                                if (orig == val) {
                                    evm.gas_refund += if (orig == 0)
                                        (GasConstants.SstoreSetGas - GasConstants.WarmStorageReadCost)
                                    else
                                        (GasConstants.SstoreResetGas - GasConstants.ColdSloadCost - GasConstants.WarmStorageReadCost);
                                }
                            }
                            try evm.storage.set(self.address, slot, val);
                            sp_ptr -= 2;
                            pc_ptr += 1;
                            continue :sw pc_ptr[0].op;
                        }
                    }
                    var st = SlowState{ .gas = gas, .sp = depth, .stack_ptr = stack_base, .stack_cap = stack_cap };
                    if (try self.runSlowOp(pc_ptr[0].data, 0x55, &st.gas, &st.sp, &st.stack_ptr, &st.stack_cap)) return .done;
                    gas = st.gas;
                    stack_base = st.stack_ptr;
                    sp_ptr = stack_base + st.sp;
                    stack_cap = st.stack_cap;
                    stack_cap_end = stack_base + stack_cap;
                    pc_ptr += 1;
                    continue :sw pc_ptr[0].op;
                },
                .fallback => {
                    const raw_pc = pc_ptr[0].data;
                    self.pc = raw_pc;
                    self.gas_remaining = gas;
                    self.stack.items.len = spDepth(sp_ptr, stack_base);
                    ip_ptr.* = ((@intFromPtr(pc_ptr) - @intFromPtr(ops_base)) >> 3) + 1;
                    return .{ .fallback = raw_pc };
                },
            }
        }

        /// Main execution loop
        pub fn execute(self: *Self) EvmError!void {
            const evm = self.getEvm();
            const observed = evm.inspector != null or
                (evm.tracer != null and evm.tracer.?.enabled) or
                (comptime config.opcode_overrides.len > 0) or
                (comptime config.loop_quota != null) or
                @import("js_callbacks.zig").jsOpcodeCallbacksEnabled();
            if (observed) {
                @branchHint(.unlikely);
                while (!self.stopped and !self.reverted and self.pc < self.bytecode.len()) {
                    if (config.loop_quota) |quota| {
                        if (self.iterations >= quota) return error.ExecutionTimeout;
                    }
                    try self.step();
                    if (config.loop_quota != null) self.iterations += 1;
                }
                return;
            }
            if (comptime config.enable_compiled_interpreter) {
                if (self.pc == 0 and !self.stopped and !self.reverted and !evm.async_active and
                    !hardfork_hooks.supportsAmsterdam(self.hardfork) and self.bytecode.code.len > 0)
                {
                    switch (evm.code_cache.lookupOrTrack(self.bytecode.code, self.hardfork)) {
                        .hit => |compiled| return self.executeCompiled(compiled),
                        .compile_now => |h| {
                            const compiled = try evm.code_cache.compileAndInsert(evm.allocator, self.bytecode.code, self.hardfork, h);
                            return self.executeCompiled(compiled);
                        },
                        .cold_skip => |h| return self.executeFast(h),
                    }
                }
                return self.executeFast(null);
            }
            return self.executeFast(null);
        }
    };
}

test "stack peek reverses indices and rejects the first position below the bottom" {
    var helper = try @import("instructions/test_helpers.zig").TestHelper.init(std.testing.allocator);
    defer helper.deinit();
    try helper.frame.pushStack(std.math.maxInt(u256));
    try helper.frame.pushStack(0);
    try std.testing.expectEqual(@as(u256, 0), try helper.frame.peekStack(0));
    try std.testing.expectEqual(std.math.maxInt(u256), try helper.frame.peekStack(1));
    try std.testing.expectError(error.StackUnderflow, helper.frame.peekStack(2));
}
