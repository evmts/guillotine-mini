import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

// The package ships the WASM. Resolve it from the package and pass the bytes.
const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm, hardfork: "osaka" });

// PUSH1 42, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN
const result = evm.callSync({ bytecode: "0x602a5f5260205ff3", gas: 100_000n });
console.log(result.success); // => true
console.log(BigInt(result.outputHex)); // => 42n
console.log(result.gasUsed, result.gasRemaining); // => 16n 99984n
