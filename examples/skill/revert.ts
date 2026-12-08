import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm });

// ABI encoding of Error("boom").
const word = (value: number) => value.toString(16).padStart(64, "0");
const boom = `0x08c379a0${word(32)}${word(4)}${"626f6f6d".padEnd(64, "0")}` as const;

// CALLDATACOPY the calldata into memory, then REVERT with it.
const reverted = evm.callSync({ bytecode: "0x365f5f37365ffd", data: boom });
console.log(reverted.success, reverted.gasUsed); // => false 37n
const decoded = evm.decodeRevert();
console.log(decoded?.kind, decoded?.reason); // => error boom

// A failed call never throws. Out of gas uses all the gas and returns no output.
const outOfGas = evm.callSync({ bytecode: "0x602a5f5260205ff3", gas: 5n });
console.log(outOfGas.success, outOfGas.gasRemaining, outOfGas.outputHex); // => false 0n 0x

// decodeRevert also decodes bytes you already hold: Panic(0x12) is division by zero.
const panic = evm.decodeRevert(`0x4e487b71${word(0x12)}`);
console.log(panic?.kind, panic?.panicCode); // => panic 18
