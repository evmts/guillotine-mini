import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";

const wasm = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
using evm = await createEvm({ wasm });

// PUSH1 1, PUSH1 2, ADD, PUSH1 0, MSTORE, PUSH1 32, PUSH1 0, RETURN
const add = "0x600160020160005260206000f3";

// EIP-3155 steps, one object per opcode, plus the summary line.
const { steps, summary } = await evm.trace({ bytecode: add });
console.log(steps.map((step) => step.opName).join(" ")); // => PUSH1 PUSH1 ADD PUSH1 MSTORE PUSH1 PUSH1 RETURN
console.log(steps[2]?.pc, steps[2]?.gasCost); // => 4 0x3
console.log(summary?.gasUsed, summary?.pass); // => 0x18 true

// Gas per opcode in folded-stack form. `svg` holds the same data as a flamegraph.
const { folded, svg } = await evm.flamegraphSvg({ bytecode: add });
console.log(folded.trim().split("\n").map((line) => line.split(";")[1]).join(", ")); // => ADD 3, MSTORE 6, PUSH1 15
console.log(svg.startsWith("<svg")); // => true

// A parent that CALLs a child. The child reads its slot 1.
const child = "0x0000000000000000000000000000000000002000";
evm.setCode(child, "0x6001545000"); // PUSH1 1, SLOAD, POP, STOP
const parent = "0x5f5f5f5f5f61200061fffff15000";

// Geth callTracer frame for the call tree.
const { callFrame } = await evm.callTrace({ bytecode: parent });
const calls = callFrame?.calls as ReadonlyArray<{ type: string; to: string }>;
console.log(callFrame?.type, calls.length, calls[0]?.to); // => CALL 1 0x0000000000000000000000000000000000002000

// EIP-2930 access list for the same call.
const { accessList } = await evm.createAccessList({ bytecode: parent });
console.log(accessList[0]?.address, accessList[0]?.storageKeys.map(BigInt)); // => 0x0000000000000000000000000000000000002000 [ 1n ]
