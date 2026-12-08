//! Optional WebAssembly host callback bridge for JS custom opcodes and precompiles.
//! Kept separate from `root_c.zig` so pure-Zig and benchmark embeds do not pull the
//! 51 C-ABI exports or a second `Evm` instantiation when importing `evm.zig`/`frame.zig`.
const std = @import("std");
const builtin = @import("builtin");

const is_wasm = builtin.target.cpu.arch == .wasm32 or builtin.target.cpu.arch == .wasm64;

var js_opcode_callbacks_enabled: bool = false;

pub fn setJsOpcodeCallbacksEnabled(enabled: bool) void {
    if (is_wasm) js_opcode_callbacks_enabled = enabled;
}

pub fn jsOpcodeCallbacksEnabled() bool {
    return is_wasm and js_opcode_callbacks_enabled;
}

const js_opcode_callback = if (is_wasm)
    struct {
        extern "env" fn js_opcode_callback(opcode: u8, frame_ptr: usize) c_int;
    }.js_opcode_callback
else
    undefined;

const js_precompile_callback = if (is_wasm)
    struct {
        extern "env" fn js_precompile_callback(
            address_ptr: [*]const u8,
            input_ptr: [*]const u8,
            input_len: usize,
            gas_limit: u64,
            output_len: *usize,
            output_ptr: *[*]u8,
            gas_used: *u64,
        ) c_int;
    }.js_precompile_callback
else
    undefined;

pub fn tryCallJsOpcodeHandler(opcode: u8, frame_ptr: usize) bool {
    if (is_wasm) {
        return js_opcode_callback(opcode, frame_ptr) != 0;
    }
    return false;
}

pub fn tryCallJsPrecompileHandler(
    address_ptr: [*]const u8,
    input_ptr: [*]const u8,
    input_len: usize,
    gas_limit: u64,
    output_len: *usize,
    output_ptr: *[*]u8,
    gas_used: *u64,
) bool {
    if (is_wasm) {
        return js_precompile_callback(
            address_ptr,
            input_ptr,
            input_len,
            gas_limit,
            output_len,
            output_ptr,
            gas_used,
        ) != 0;
    }
    return false;
}

test "js_callbacks: native no-op defaults" {
    setJsOpcodeCallbacksEnabled(true);
    try std.testing.expect(!jsOpcodeCallbacksEnabled());
    try std.testing.expect(!tryCallJsOpcodeHandler(0x01, 0));
    var out_len: usize = 0;
    var out_ptr: [*]u8 = undefined;
    var gas_used: u64 = 0;
    const dummy = @as([20]u8, @splat(0));
    try std.testing.expect(!tryCallJsPrecompileHandler(&dummy, &dummy, 0, 0, &out_len, &out_ptr, &gas_used));
}
