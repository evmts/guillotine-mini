import { readFileSync } from "node:fs";
import { createEvm, type StateProvider } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));

// Answer state reads from memory. Nothing here touches the network.
const reads: string[] = [];
const stateProvider: StateProvider = {
  async getStorageAt(address, slot) {
    reads.push(`${address} slot ${BigInt(slot)}`);
    return `0x${"2a".padStart(64, "0")}`;
  },
  getBalance: async () => 0n,
  getCode: async () => new Uint8Array(0),
  getTransactionCount: async () => 0n,
};

using evm = await createEvm({ wasm, stateProvider });

// PUSH0, SLOAD, PUSH0, MSTORE, PUSH1 32, PUSH0, RETURN.
// The EVM pauses at SLOAD, asks the provider for slot 0, then resumes.
const result = await evm.call({ bytecode: "0x5f545f5260205ff3" });
console.log(BigInt(result.outputHex)); // => 42n
console.log(reads.join()); // => 0x0000000000000000000000000000000000000200 slot 0
