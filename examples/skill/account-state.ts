import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm });

// A counter: add 1 to slot 0, emit LOG1 with topic 7, return the new value.
const counter = "0x5f5460010180600055600052600760205fa160205ff3";
const address = "0x0000000000000000000000000000000000001000";
evm.setCode(address, counter);
evm.setStorage(address, 0n, 41n);

const first = evm.callSync({ to: address });
console.log(BigInt(first.outputHex), first.gasUsed); // => 42n 6042n
console.log(first.logs.length, BigInt(first.logs[0]?.topics[0] ?? "0x0")); // => 1 7n
console.log(first.storageChanges.length, evm.getStorage(address, 0n)); // => 1 42n

// State stays on the instance, so the next call reads 42 from slot 0.
const second = evm.callSync({ to: address });
console.log(BigInt(second.outputHex)); // => 43n
