import { readFile } from "node:fs/promises";
import { WASI } from "node:wasi";

// Node resolves the WASM path without loading the TypeScript entry point.
const bytes = await readFile(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
const wasi = new WASI({ version: "preview1" });
const { instance } = await WebAssembly.instantiate(bytes, {
  wasi_snapshot_preview1: wasi.wasiImport,
  // Returning 0 selects the built-in opcode and precompile implementations.
  env: { js_opcode_callback: () => 0, js_precompile_callback: () => 0 },
});
wasi.initialize(instance);
const api = instance.exports;

const buffers = [];
function alloc(data) {
  const pointer = api.evm_alloc(data.length);
  if (!pointer) throw new Error("evm_alloc failed");
  // Take a fresh view after every allocation: memory growth detaches old views.
  new Uint8Array(api.memory.buffer, pointer, data.length).set(data);
  buffers.push([pointer, data.length]);
  return pointer;
}

let handle = 0;
try {
  const fork = new TextEncoder().encode("osaka");
  handle = api.evm_create(alloc(fork), fork.length, 0);
  if (!handle) throw new Error("evm_create failed");

  const address = new Uint8Array(20);
  address[18] = 0x10; // 0x1000. On Osaka 0x0100 is the P256VERIFY precompile.
  const to = alloc(address);
  const zero = alloc(new Uint8Array(32));

  // PUSH1 42, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
  const code = Uint8Array.from([0x60, 0x2a, 0x5f, 0x52, 0x60, 0x20, 0x5f, 0xf3]);
  if (!api.evm_set_bytecode(handle, alloc(code), code.length)) throw new Error("evm_set_bytecode failed");
  // Arguments: handle, gas, caller, address, value, calldata pointer, calldata length.
  if (!api.evm_set_execution_context(handle, 100_000n, to, to, zero, zero, 0)) {
    throw new Error("evm_set_execution_context failed");
  }

  console.log(api.evm_execute(handle) === 1); // => true
  const length = api.evm_get_output_len(handle);
  const output = alloc(new Uint8Array(length));
  api.evm_get_output(handle, output, length);
  console.log(length, new Uint8Array(api.memory.buffer, output, length)[31]); // => 32 42
  console.log(api.evm_get_gas_used(handle)); // => 16n
} finally {
  if (handle) api.evm_destroy(handle);
  for (const [pointer, length] of buffers.reverse()) api.evm_free(pointer, length);
}
