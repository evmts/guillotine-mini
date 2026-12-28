const std = @import("std");
const builtin = @import("builtin");
const primitives = @import("voltaire");
const Hardfork = primitives.Hardfork;
const Address = primitives.Address.Address;

/// Custom precompile implementation with optional context pointer for FFI
pub const PrecompileOverride = struct {
    address: Address,
    execute: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput,
    context: ?*anyopaque = null, // Optional context for FFI handlers
};

/// Precompile output result
pub const PrecompileOutput = struct {
    output: []const u8,
    gas_used: u64,
    success: bool,
};

/// Custom opcode handler override
pub const OpcodeOverride = struct {
    opcode: u8,
    handler: *const anyopaque,
};

/// Calling convention for the functions that run before and after a child call.
/// Separate functions keep their locals off the stack while the child runs. Each has
/// one caller, so `ReleaseSmall` inlines it to stay within the WebAssembly size budget.
pub const call_phase: std.builtin.CallingConvention = if (builtin.mode == .small) .@"inline" else .auto;

/// Configuration for the minimal EVM
/// This is a simplified version of the performance EVM config
/// focusing on constants and basic settings
pub const EvmConfig = struct {
    /// Only the EVMC entry point delegates message execution to a foreign host.
    enable_evmc_frames: bool = false,

    /// Default hardfork for the EVM
    hardfork: Hardfork = Hardfork.DEFAULT,

    /// The maximum stack size for the EVM. Defaults to 1024
    stack_size: u12 = 1024,

    /// The maximum amount of bytes allowed in contract code
    max_bytecode_size: u32 = 24576,

    /// The maximum amount of bytes allowed in contract deployment
    max_initcode_size: u32 = 49152,

    /// The maximum gas limit for a block
    block_gas_limit: u64 = 30_000_000,

    /// Memory configuration
    memory_initial_capacity: usize = 4096,

    /// Maximum linear memory in bytes. By default, gas and the frame's u32
    /// address space bound expansion. Embedders can impose a smaller ceiling.
    memory_limit: u64 = std.math.maxInt(u32) - 31,

    /// Maximum call depth allowed in the EVM (defaults to 1024 levels)
    max_call_depth: u16 = 1024,

    /// Custom opcode handler overrides
    /// These will override the default handlers in frame
    /// Set to empty slice for no overrides
    opcode_overrides: []const OpcodeOverride = &.{},

    /// Custom precompile implementations
    /// These will override or add new precompiles
    /// Set to empty slice for no overrides
    precompile_overrides: []const PrecompileOverride = &.{},

    /// Optional per-frame opcode step limit for sandboxes and fuzzers.
    /// null (default in every build mode) = unlimited; gas alone bounds execution,
    /// as consensus requires. A value N makes a frame return `error.ExecutionTimeout`
    /// after N steps, which is NOT consensus-safe.
    loop_quota: ?u32 = null,

    /// Enable basic-block fused compiled bytecode interpreter on hot native paths.
    /// Set to `false` for minimal binary size (e.g. `wasm32` reactor builds) or
    /// differential verification against the step-by-step reference interpreter.
    enable_compiled_interpreter: bool = true,

    /// Enable EIP-7928 Block-Level Access List (BAL) recorder hooks.
    /// Set to `false` on minimal WASM reactors that do not expose the BAL recorder API.
    enable_bal_recorder: bool = true,

    /// Enable system contract updates (EIP-4788 beacon roots, EIP-2935 historical block hashes)
    /// When true, these contracts are updated at the start of each transaction
    enable_beacon_roots: bool = true,

    enable_historical_block_hashes: bool = true,

    enable_validator_deposits: bool = true,

    enable_validator_withdrawals: bool = true,

    /// Generate configuration from build options
    pub fn fromBuildOptions() EvmConfig {
        const build_options = @import("build_options");

        var config = EvmConfig{};

        // Apply build options
        if (build_options.hardfork) |name| config.hardfork = getHardforkFromString(name);
        config.max_call_depth = build_options.max_call_depth orelse config.max_call_depth;
        config.stack_size = build_options.stack_size orelse config.stack_size;
        config.max_bytecode_size = build_options.max_bytecode_size orelse config.max_bytecode_size;
        config.max_initcode_size = build_options.max_initcode_size orelse config.max_initcode_size;
        config.block_gas_limit = build_options.block_gas_limit orelse config.block_gas_limit;
        config.memory_initial_capacity = build_options.memory_initial_capacity orelse config.memory_initial_capacity;
        config.memory_limit = build_options.memory_limit orelse config.memory_limit;

        return config;
    }

    /// Get the hardfork enum from a build-option string.
    /// Accepts any `Hardfork` tag name (e.g. "OSAKA") plus legacy short aliases.
    /// Unknown strings select the default fork.
    fn getHardforkFromString(hardfork_str: []const u8) Hardfork {
        if (std.ascii.eqlIgnoreCase(hardfork_str, "TANGERINE")) return .TANGERINE_WHISTLE;
        if (std.ascii.eqlIgnoreCase(hardfork_str, "SPURIOUS")) return .SPURIOUS_DRAGON;
        return std.meta.stringToEnum(Hardfork, hardfork_str) orelse
            Hardfork.fromString(hardfork_str) orelse Hardfork.DEFAULT;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;

test "EvmConfig - hardfork names and build options" {
    inline for (std.meta.tags(Hardfork)) |fork| {
        try testing.expectEqual(fork, EvmConfig.getHardforkFromString(@tagName(fork)));
    }
    try testing.expectEqual(Hardfork.TANGERINE_WHISTLE, EvmConfig.getHardforkFromString("TANGERINE"));
    try testing.expectEqual(Hardfork.SPURIOUS_DRAGON, EvmConfig.getHardforkFromString("SPURIOUS"));
    try testing.expectEqual(Hardfork.OSAKA, EvmConfig.getHardforkFromString("Osaka"));
    try testing.expectEqual(Hardfork.DEFAULT, EvmConfig.getHardforkFromString("unknown"));
    const options = @import("build_options");
    const config = EvmConfig.fromBuildOptions();
    try testing.expectEqual(EvmConfig.getHardforkFromString(options.hardfork orelse ""), config.hardfork);
    try testing.expectEqual(options.stack_size orelse (EvmConfig{}).stack_size, config.stack_size);
}

test "EvmConfig - default initialization" {
    const config = EvmConfig{};

    try testing.expectEqual(Hardfork.DEFAULT, config.hardfork);
    try testing.expectEqual(@as(u12, 1024), config.stack_size);
    try testing.expectEqual(@as(u32, 24576), config.max_bytecode_size);
    try testing.expectEqual(@as(u32, 49152), config.max_initcode_size);
    try testing.expectEqual(@as(u64, 30_000_000), config.block_gas_limit);
    try testing.expectEqual(@as(usize, 4096), config.memory_initial_capacity);
    try testing.expectEqual(@as(u64, std.math.maxInt(u32) - 31), config.memory_limit);
    try testing.expectEqual(@as(u16, 1024), config.max_call_depth);
}

test "EvmConfig - custom configuration" {
    const config = EvmConfig{
        .hardfork = .BERLIN,
        .stack_size = 512,
        .max_bytecode_size = 12288,
        .max_call_depth = 512,
    };

    try testing.expectEqual(Hardfork.BERLIN, config.hardfork);
    try testing.expectEqual(@as(u12, 512), config.stack_size);
    try testing.expectEqual(@as(u32, 12288), config.max_bytecode_size);
    try testing.expectEqual(@as(u16, 512), config.max_call_depth);
}

test "EvmConfig - hardfork variations" {
    const configs = [_]EvmConfig{
        EvmConfig{ .hardfork = .FRONTIER },
        EvmConfig{ .hardfork = .HOMESTEAD },
        EvmConfig{ .hardfork = .BYZANTIUM },
        EvmConfig{ .hardfork = .BERLIN },
        EvmConfig{ .hardfork = .LONDON },
        EvmConfig{ .hardfork = .SHANGHAI },
        EvmConfig{ .hardfork = .CANCUN },
        EvmConfig{ .hardfork = .PRAGUE },
    };

    inline for (configs) |config| {
        // All should have same default non-hardfork settings
        try testing.expectEqual(@as(u12, 1024), config.stack_size);
        try testing.expectEqual(@as(u16, 1024), config.max_call_depth);
    }
}

test "EvmConfig - opcode overrides" {
    const config = EvmConfig{
        .opcode_overrides = &[_]OpcodeOverride{
            .{ .opcode = 0x01, .handler = @ptrCast(&struct {
                fn dummy() void {}
            }.dummy) },
        },
    };

    try testing.expectEqual(@as(usize, 1), config.opcode_overrides.len);
    try testing.expectEqual(@as(u8, 0x01), config.opcode_overrides[0].opcode);
}

test "EvmConfig - precompile overrides" {
    const config = EvmConfig{
        .precompile_overrides = &[_]PrecompileOverride{
            .{
                .address = Address.fromU256(1),
                .execute = struct {
                    fn exec(ctx: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8, gas_limit: u64) anyerror!PrecompileOutput {
                        _ = ctx;
                        _ = allocator;
                        _ = input;
                        _ = gas_limit;
                        return PrecompileOutput{
                            .output = &.{},
                            .gas_used = 3000,
                            .success = true,
                        };
                    }
                }.exec,
                .context = null,
            },
        },
    };

    try testing.expectEqual(@as(usize, 1), config.precompile_overrides.len);
    try testing.expectEqual(Address.fromU256(1), config.precompile_overrides[0].address);
}

test "EvmConfig - loop quota" {
    // Default is unlimited in every build mode: execution is bounded by gas only.
    const default_config = EvmConfig{};
    try testing.expectEqual(@as(?u32, null), default_config.loop_quota);

    const debug_config = EvmConfig{ .loop_quota = 1_000_000 };
    try testing.expectEqual(@as(?u32, 1_000_000), debug_config.loop_quota);

    const no_quota_config = EvmConfig{ .loop_quota = null };
    try testing.expectEqual(@as(?u32, null), no_quota_config.loop_quota);
}

test "EvmConfig - system contract flags" {
    const config = EvmConfig{
        .enable_beacon_roots = false,
        .enable_historical_block_hashes = false,
        .enable_validator_deposits = false,
        .enable_validator_withdrawals = false,
    };

    try testing.expectEqual(false, config.enable_beacon_roots);
    try testing.expectEqual(false, config.enable_historical_block_hashes);
    try testing.expectEqual(false, config.enable_validator_deposits);
    try testing.expectEqual(false, config.enable_validator_withdrawals);
}

test "EvmConfig - getHardforkFromString parses every Hardfork tag" {
    for (std.enums.values(Hardfork)) |fork| {
        try testing.expectEqual(fork, EvmConfig.getHardforkFromString(@tagName(fork)));
    }
}

test "EvmConfig - getHardforkFromString parses OSAKA and PRAGUE" {
    try testing.expectEqual(Hardfork.OSAKA, EvmConfig.getHardforkFromString("OSAKA"));
    try testing.expectEqual(Hardfork.PRAGUE, EvmConfig.getHardforkFromString("PRAGUE"));
}

test "EvmConfig - getHardforkFromString legacy aliases" {
    try testing.expectEqual(Hardfork.TANGERINE_WHISTLE, EvmConfig.getHardforkFromString("TANGERINE"));
    try testing.expectEqual(Hardfork.SPURIOUS_DRAGON, EvmConfig.getHardforkFromString("SPURIOUS"));
}

test "EvmConfig - getHardforkFromString unknown falls back to the default fork" {
    try testing.expectEqual(Hardfork.DEFAULT, EvmConfig.getHardforkFromString("NOT_A_FORK"));
    try testing.expectEqual(Hardfork.DEFAULT, EvmConfig.getHardforkFromString(""));
    try testing.expectEqual(Hardfork.OSAKA, EvmConfig.getHardforkFromString("osaka"));
}
