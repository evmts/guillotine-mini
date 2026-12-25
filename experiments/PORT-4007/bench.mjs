// node bench.mjs [--quick]   Prints JSON lines; every timed run is checked against the original.
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { createEvm } from "@tevm/guillotine-mini";
import { createForkRunner, RpcClient } from "./src/index.mjs";
import { original, rerunWithZeros, nodeAccessList } from "./src/comparators.mjs";
import { observable, startRpc } from "./src/harness.mjs";
import { buildWorld } from "./src/workloads.mjs";

const quick = process.argv.includes("--quick");
const coldMode = process.argv.indexOf("--cold-one");
const wasmBytes = readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm")));
const world = buildWorld();
const modes = {
  original: (o, p) => original(o, p),
  rerun: (o, p) => rerunWithZeros({ ...o, client: new RpcClient(o.rpcUrl) }, p),
  accessList: (o, p) => nodeAccessList({ ...o, client: new RpcClient(o.rpcUrl) }, p),
  scout: async (o, p) => (await createForkRunner(o).run(p)).result,
  scoutHint: async (o, p) => (await createForkRunner({ ...o, nodeHint: true }).run(p)).result,
};
if (coldMode > 0) {
  const [, , , mode, call, url] = process.argv;
  await fetch(`${url}/control`, { method: "POST", body: "{}" }); // connection setup is not what is measured
  const t = performance.now();
  await modes[mode]({ wasm: await WebAssembly.compile(wasmBytes), rpcUrl: url, hardfork: "cancun" }, world.calls[call]);
  console.log(performance.now() - t);
  process.exit(0);
}
const wasm = await WebAssembly.compile(wasmBytes);
const rpc = await startRpc();
const base = { wasm, rpcUrl: rpc.url, hardfork: "cancun" };
const median = (a) => a.slice().sort((x, y) => x - y)[a.length >> 1];
const all = Object.keys(world.calls), names = Object.keys(modes);
let mismatches = 0, checked = 0;

async function measure(label, cfg, calls, reps, use = names) {
  for (const call of calls) {
    await rpc.reset();
    const want = observable(await original(base, world.calls[call]));
    const time = Object.fromEntries(use.map((m) => [m, []])), http = {}, items = {}, errors = {};
    for (let r = 0; r < reps; r++) {
      for (let k = 0; k < use.length; k++) {
        const m = use[(k + r) % use.length];
        await rpc.reset(cfg);
        const t = performance.now();
        try {
          const got = observable(await modes[m](base, world.calls[call]));
          time[m].push(performance.now() - t);
          checked++;
          if (got !== want) mismatches++;
        } catch (e) { errors[m] = e.message.slice(0, 60); }
        const s = await rpc.stats();
        http[m] = s.http; items[m] = s.items;
      }
    }
    const row = { label, call, reps };
    for (const m of use) row[m] = errors[m] && !time[m].length ? { error: errors[m] } : { ms: +median(time[m]).toFixed(1), min: +Math.min(...time[m]).toFixed(1), max: +Math.max(...time[m]).toFixed(1), http: http[m], items: items[m], ...(errors[m] ? { failures: reps - time[m].length } : {}) };
    console.log(JSON.stringify(row));
  }
}
for (const m of names) for (const c of all) for (let i = 0; i < 2; i++) { await rpc.reset(); await modes[m](base, world.calls[c]); } // warm the JIT
const rep = world.representative;
const lean = names.filter((m) => m !== "rerun");
await measure("rtt50", { rtt: 50 }, all, quick ? 1 : 3);
if (!quick) {
  await measure("rtt20", { rtt: 20 }, rep, 3);
  await measure("rtt100", { rtt: 100 }, rep, 2, lean);
  await measure("rtt0", { rtt: 0 }, all, 5);
  await measure("rtt50+jitter50", { rtt: 50, jitter: 50 }, ["swap-3-hops"], 2, lean);
  await measure("rtt50,noBatch", { rtt: 50, batch: false }, rep, 2, lean);
  await measure("rtt50,2ms-serial-per-item", { rtt: 50, perItemMs: 2 }, rep, 2, lean);
  await measure("rtt50,noAccessList", { rtt: 50, accessList: false }, ["swap-3-hops"], 2, lean);
  await measure("rtt50,1-in-20-items-fail", { rtt: 50, failEvery: 20 }, ["swap-3-hops", "wallet-40-tokens"], 2, lean);
  for (const call of rep) {
    const row = { label: "trace rtt50", call };
    for (const mode of ["original", "scout"]) {
      await rpc.reset({ rtt: 50 });
      const t = performance.now();
      let r;
      if (mode === "original") { const evm = await createEvm(base); r = await evm.trace(world.calls[call]); evm.dispose(); }
      else r = (await createForkRunner(base).run(world.calls[call], "trace")).result;
      row[mode] = { ms: Math.round(performance.now() - t), steps: r.steps.length, bytes: r.rawJsonl.length };
    }
    console.log(JSON.stringify(row));
  }
  await rpc.reset({ rtt: 50 });
  for (const mode of ["original", "scout", "scoutHint"]) {
    const ms = [0, 1, 2].map(() => Number(spawnSync(process.execPath, [new URL(import.meta.url).pathname, "--cold-one", mode, "wallet-40-tokens", rpc.url]).stdout));
    console.log(JSON.stringify({ label: "cold-process rtt50", call: "wallet-40-tokens", mode, ms: ms.map((x) => +x.toFixed(1)) }));
  }
}
console.log(JSON.stringify({ parity: { checked, mismatches } }));
rpc.stop();
process.exit(mismatches ? 1 : 0);
