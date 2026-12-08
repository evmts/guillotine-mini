import { readFileSync } from "node:fs";
import { createEvm, precompileFileName } from "@tevm/guillotine-mini";

const load = (specifier: string) => readFileSync(new URL(import.meta.resolve(specifier)));

// The core has no precompile linked in. Load only the ones you call.
const core = load("@tevm/guillotine-mini/wasm/core");
const sha256 = load(`@tevm/guillotine-mini/wasm/${precompileFileName(0x02)}`);
console.log(precompileFileName(0x02), precompileFileName(0x100)); // => precompile-02.wasm precompile-100.wasm

using evm = await createEvm({ wasm: core, precompiles: [sha256] });

// SHA-256 of "abc" through precompile 0x02.
const digest = evm.callSync({ to: "0x0000000000000000000000000000000000000002", data: "0x616263" });
console.log(digest.outputHex); // => 0xba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
console.log(digest.gasUsed); // => 72n

// Calling a precompile that was not loaded throws.
try {
  evm.callSync({ to: "0x0000000000000000000000000000000000000003", data: "0x00" });
} catch (error) {
  console.log((error as Error).message); // => Missing WASM precompile 0x3
}
