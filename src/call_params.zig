const std = @import("std");
const primitives = @import("voltaire");
const Address = primitives.Address;
const EvmConfig = @import("evm_config.zig").EvmConfig;

pub fn CallParams(comptime config: EvmConfig) type {
    return union(enum) {
        /// Regular CALL operation
        call: struct {
            caller: Address,
            to: Address,
            value: u256,
            input: []const u8,
            gas: u64,
        },
        /// CALLCODE operation: execute external code with current storage/context
        /// Executes code at `to`, but uses caller's storage and address context
        callcode: struct {
            caller: Address,
            to: Address,
            value: u256,
            input: []const u8,
            gas: u64,
        },
        /// DELEGATECALL operation (preserves caller context)
        delegatecall: struct {
            caller: Address, // Original caller, not current contract
            to: Address,
            input: []const u8,
            gas: u64,
            /// Call value inherited from the parent frame (EIP-7). Visible to CALLVALUE in
            /// the child; never transferred.
            value: u256 = 0,
        },
        /// STATICCALL operation (read-only)
        staticcall: struct {
            caller: Address,
            to: Address,
            input: []const u8,
            gas: u64,
        },
        /// CREATE operation
        create: struct {
            caller: Address,
            value: u256,
            init_code: []const u8,
            gas: u64,
        },
        /// CREATE2 operation
        create2: struct {
            caller: Address,
            value: u256,
            init_code: []const u8,
            salt: u256,
            gas: u64,
        },

        pub const ValidationError = error{
            GasZeroError,
            InvalidInputSize,
            InvalidInitCodeSize,
            InvalidCreateValue,
            InvalidStaticCallValue,
        };

        /// Validate call parameters against fork-independent invariants.
        ///
        /// Protocol size limits are fork-dependent and enforced during execution:
        /// EIP-3860 initcode limits run in `Evm.inner_create` (Shanghai+ only), and
        /// calldata has no protocol size cap beyond the gas it costs.
        pub fn validate(self: @This()) ValidationError!void {
            _ = self;
        }

        /// EIP-3860 applies only to creation on Shanghai and later forks.
        pub fn validateForHardfork(self: @This(), hardfork: primitives.Hardfork) ValidationError!void {
            try self.validate();
            if (self.isCreate() and hardfork.isAtLeast(.SHANGHAI) and self.getInput().len > config.max_initcode_size)
                return error.InvalidInitCodeSize;
        }

        /// Get the gas limit for this call operation
        pub fn getGas(self: @This()) u64 {
            return switch (self) {
                .call => |params| params.gas,
                .callcode => |params| params.gas,
                .delegatecall => |params| params.gas,
                .staticcall => |params| params.gas,
                .create => |params| params.gas,
                .create2 => |params| params.gas,
            };
        }

        /// Set the gas limit for this call operation
        pub fn setGas(self: *@This(), gas: u64) void {
            switch (self.*) {
                .call => |*params| params.gas = gas,
                .callcode => |*params| params.gas = gas,
                .delegatecall => |*params| params.gas = gas,
                .staticcall => |*params| params.gas = gas,
                .create => |*params| params.gas = gas,
                .create2 => |*params| params.gas = gas,
            }
        }

        /// Get the caller address for this call operation
        pub fn getCaller(self: @This()) Address {
            return switch (self) {
                .call => |params| params.caller,
                .callcode => |params| params.caller,
                .delegatecall => |params| params.caller,
                .staticcall => |params| params.caller,
                .create => |params| params.caller,
                .create2 => |params| params.caller,
            };
        }

        /// Get the input data for this call operation (empty for CREATE operations)
        pub fn getInput(self: @This()) []const u8 {
            return switch (self) {
                .call => |params| params.input,
                .callcode => |params| params.input,
                .delegatecall => |params| params.input,
                .staticcall => |params| params.input,
                .create => |params| params.init_code,
                .create2 => |params| params.init_code,
            };
        }

        /// Check if this call operation transfers value
        pub fn hasValue(self: @This()) bool {
            return switch (self) {
                .call => |params| params.value > 0,
                .callcode => |params| params.value > 0,
                .delegatecall => false, // DELEGATECALL preserves value from parent context
                .staticcall => false, // STATICCALL cannot transfer value
                .create => |params| params.value > 0,
                .create2 => |params| params.value > 0,
            };
        }

        /// Check if this is a read-only operation
        pub fn isReadOnly(self: @This()) bool {
            return switch (self) {
                .staticcall => true,
                else => false,
            };
        }

        /// Check if this is a contract creation operation
        pub fn isCreate(self: @This()) bool {
            return switch (self) {
                .create, .create2 => true,
                else => false,
            };
        }

        /// Creates a deep copy of the CallParams
        /// Allocates new memory for all dynamic data (input/init_code)
        pub fn clone(self: @This(), allocator: std.mem.Allocator) !@This() {
            return switch (self) {
                .call => |params| blk: {
                    const cloned_input = try allocator.dupe(u8, params.input);
                    break :blk @This(){ .call = .{
                        .caller = params.caller,
                        .to = params.to,
                        .value = params.value,
                        .input = cloned_input,
                        .gas = params.gas,
                    } };
                },
                .callcode => |params| blk: {
                    const cloned_input = try allocator.dupe(u8, params.input);
                    break :blk @This(){ .callcode = .{
                        .caller = params.caller,
                        .to = params.to,
                        .value = params.value,
                        .input = cloned_input,
                        .gas = params.gas,
                    } };
                },
                .delegatecall => |params| blk: {
                    const cloned_input = try allocator.dupe(u8, params.input);
                    break :blk @This(){ .delegatecall = .{
                        .caller = params.caller,
                        .to = params.to,
                        .input = cloned_input,
                        .gas = params.gas,
                        .value = params.value,
                    } };
                },
                .staticcall => |params| blk: {
                    const cloned_input = try allocator.dupe(u8, params.input);
                    break :blk @This(){ .staticcall = .{
                        .caller = params.caller,
                        .to = params.to,
                        .input = cloned_input,
                        .gas = params.gas,
                    } };
                },
                .create => |params| blk: {
                    const cloned_init_code = try allocator.dupe(u8, params.init_code);
                    break :blk @This(){ .create = .{
                        .caller = params.caller,
                        .value = params.value,
                        .init_code = cloned_init_code,
                        .gas = params.gas,
                    } };
                },
                .create2 => |params| blk: {
                    const cloned_init_code = try allocator.dupe(u8, params.init_code);
                    break :blk @This(){ .create2 = .{
                        .caller = params.caller,
                        .value = params.value,
                        .init_code = cloned_init_code,
                        .salt = params.salt,
                        .gas = params.gas,
                    } };
                },
            };
        }

        /// Frees memory allocated by clone()
        /// Must be called when the cloned CallParams is no longer needed
        pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
            switch (self) {
                .call => |params| allocator.free(params.input),
                .callcode => |params| allocator.free(params.input),
                .delegatecall => |params| allocator.free(params.input),
                .staticcall => |params| allocator.free(params.input),
                .create => |params| allocator.free(params.init_code),
                .create2 => |params| allocator.free(params.init_code),
            }
        }

        /// Get the target address for the call (returns null for CREATE operations)
        pub fn get_to(self: @This()) ?primitives.Address {
            return switch (self) {
                .call => |p| p.to,
                .callcode => |p| p.to,
                .delegatecall => |p| p.to,
                .staticcall => |p| p.to,
                .create, .create2 => null,
            };
        }
    };
}

test "CallParams hardfork validation, accessors, and clone/deinit lifecycle" {
    const testing = std.testing;
    const DefaultParams = CallParams(.{});
    const caller = Address.fromU256(0x101);
    const callee = Address.fromU256(0x202);

    // EIP-3860 initcode size cap applies only from Shanghai onward.
    const max_init = @as([49_152]u8, @splat(0x00));
    const over_init = @as([49_153]u8, @splat(0x00));
    const at_limit: DefaultParams = .{ .create = .{
        .caller = caller,
        .value = 0,
        .init_code = &max_init,
        .gas = 100_000,
    } };
    const over_limit: DefaultParams = .{ .create2 = .{
        .caller = caller,
        .value = 5,
        .init_code = &over_init,
        .salt = 99,
        .gas = 100_000,
    } };
    try at_limit.validateForHardfork(.SHANGHAI);
    try over_limit.validateForHardfork(.MERGE);
    try testing.expectError(error.InvalidInitCodeSize, over_limit.validateForHardfork(.SHANGHAI));
    try testing.expectError(error.InvalidInitCodeSize, over_limit.validateForHardfork(.OSAKA));

    // Value / read-only / create / target classification across call kinds.
    var call_p: DefaultParams = .{ .call = .{
        .caller = caller,
        .to = callee,
        .value = 1,
        .input = "abc",
        .gas = 50_000,
    } };
    const del_p: DefaultParams = .{ .delegatecall = .{
        .caller = caller,
        .to = callee,
        .value = 10,
        .input = "def",
        .gas = 40_000,
    } };
    const static_p: DefaultParams = .{ .staticcall = .{
        .caller = caller,
        .to = callee,
        .input = "ghi",
        .gas = 30_000,
    } };
    try testing.expect(call_p.hasValue());
    try testing.expect(!del_p.hasValue());
    try testing.expect(!static_p.hasValue());
    try testing.expect(static_p.isReadOnly());
    try testing.expect(!call_p.isReadOnly());
    try testing.expect(over_limit.isCreate());
    try testing.expectEqual(@as(?Address, null), over_limit.get_to());
    try testing.expect(call_p.get_to().?.equals(callee));

    call_p.setGas(12_345);
    try testing.expectEqual(@as(u64, 12_345), call_p.getGas());

    // Deep clone + deinit must leak zero bytes across every variant.
    const variants = [_]DefaultParams{
        call_p,
        .{ .callcode = .{ .caller = caller, .to = callee, .value = 2, .input = "cc", .gas = 10 } },
        del_p,
        static_p,
        .{ .create = .{ .caller = caller, .value = 0, .init_code = "ic", .gas = 20 } },
        .{ .create2 = .{ .caller = caller, .value = 1, .init_code = "ic2", .salt = 7, .gas = 30 } },
    };
    for (variants) |v| {
        const cloned = try v.clone(testing.allocator);
        defer cloned.deinit(testing.allocator);
        try testing.expectEqualSlices(u8, v.getInput(), cloned.getInput());
        try testing.expectEqual(v.getGas(), cloned.getGas());
        try testing.expect(v.getCaller().equals(cloned.getCaller()));
    }
}
