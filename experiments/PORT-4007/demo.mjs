// node demo.mjs   One forked swap at 60 ms RTT, original vs lookahead, then a what-if on edited state.
import { readFileSync } from "node:fs";
import { createForkRunner } from "./src/index.mjs";
import { original } from "./src/comparators.mjs";
import { observable, startRpc } from "./src/harness.mjs";
import { buildWorld } from "./src/workloads.mjs";

const wasm = await WebAssembly.compile(readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm"))));
const world = buildWorld(), rpc = await startRpc(), base = { wasm, rpcUrl: rpc.url, hardfork: "cancun" };
const params = world.calls["swap-3-hops"];
const timed = async (label, f) => {
  await rpc.reset({ rtt: 60 });
  const t = performance.now(), r = await f(), ms = performance.now() - t, s = await rpc.stats();
  console.log(`${label.padEnd(34)} ${ms.toFixed(0).padStart(5)} ms  ${String(s.http).padStart(3)} HTTP  out=${BigInt(r.outputHex)}`);
  return r;
};
const a = await timed("original SDK", () => original(base, params));
const b = await timed("lookahead", async () => (await createForkRunner(base).run(params)).result);
const c = await timed("lookahead + node hint", async () => (await createForkRunner({ ...base, nodeHint: true }).run(params)).result);
console.log("identical results:", observable(a) === observable(b) && observable(b) === observable(c));
// Halve the last pool's payout reserve and trace the result locally.
const pool = Object.keys(world.accounts).find((a) => a.endsWith("5000000002"));
const edited = { ...params, overrides: { [pool]: { storage: { "0x3": 2500n * 10n ** 18n } } } };
await timed("what-if: thinner pool + step trace", async () => (await createForkRunner(base).run(edited, "trace")).result.result);
rpc.stop();
