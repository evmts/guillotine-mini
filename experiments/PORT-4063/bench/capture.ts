/**
 * Cost of capturing one payroll run, one fresh process per cell.
 *   playground  what docs/src/components/WasmPlayground.tsx enables: JSON trace with memory bytes, parsed
 *   lean-json   best use of today's trace API: no memory, storage or return data, parsed
 *   causal      this prototype: dependence graph built during execution
 */
import fs from "node:fs";
import { spawnSync } from "node:child_process";
import { createEvm } from "@tevm/guillotine-mini";
import { loadContracts, payroll } from "../fixtures/scenarios.ts";
import { WASM_PATH, newEngine } from "../test/engine.ts";

type H = `0x${string}`;
const [mode, staffArg] = process.argv.slice(2);
if (mode && staffArg) {
  const engine = await newEngine();
  // The last payment fails, so the whole run has to be captured to explain it.
  const staff = Number(staffArg);
  const s = payroll(engine, loadContracts(), { staff, balance: BigInt(staff) * 1_002n - 1n });
  let steps = 0;
  let ms = 0;
  let payload = 0;
  if (mode === "causal") {
    const r = engine.record(s);
    ms = r.ms;
    steps = r.recorder.graph.steps;
    payload = r.recorder.graph.bytes();
  } else {
    const evm = await createEvm({ wasm: fs.readFileSync(WASM_PATH), blockContext: { timestamp: s.block?.timestamp ?? 1n } });
    for (const [a, acc] of Object.entries(s.accounts)) {
      if (acc.code) evm.setCode(a as H, acc.code as H);
      for (const [k, v] of Object.entries(acc.storage ?? {})) evm.setStorage(a as H, k as H, v);
    }
    const full = mode === "playground";
    const t0 = performance.now();
    const r = await evm.trace({ to: s.to as H, caller: s.caller as H, data: s.data as H, gas: s.gas }, { enableMemory: full, enableReturnData: full, disableStorage: !full });
    ms = performance.now() - t0;
    steps = r.steps.length;
    payload = r.rawJsonl.length;
  }
  console.log(JSON.stringify({ steps, ms, payload, rss: process.resourceUsage().maxRSS * 1024 }));
} else {
  const sizes = (process.env.STAFF ?? "10,50,200,800,2400").split(",");
  const repeat = Number(process.env.REPEAT ?? 5);
  const mb = (n: number): string => (n / 1e6).toFixed(1);
  console.log("mode        staff     steps   median ms     min-max ms    payload MB   peak RSS MB");
  for (const staff of sizes) for (const m of ["playground", "lean-json", "causal"]) {
    const runs: Array<{ steps: number; ms: number; payload: number; rss: number }> = [];
    let failure = "";
    for (let i = 0; i < repeat && failure === ""; i++) {
      const p = spawnSync(process.execPath, ["--no-warnings", import.meta.filename, m, staff], { encoding: "utf8", timeout: 120_000, maxBuffer: 1 << 26 });
      if (p.status === 0) runs.push(JSON.parse(p.stdout) as (typeof runs)[number]);
      else failure = p.error?.message ?? (p.stderr.split("\n").find((l) => /Error|FATAL/.test(l)) ?? `exit ${p.status} ${p.signal}`).trim();
    }
    if (failure) { console.log(`${m.padEnd(11)} ${staff.padStart(5)}   FAILED: ${failure.slice(0, 110)}`); continue; }
    if (runs.some((r) => r.steps === 0)) { console.log(`${m.padEnd(11)} ${staff.padStart(5)}   EMPTY TRACE: the EVM ran out of WASM memory and reported 0 steps`); continue; }
    runs.sort((a, b) => a.ms - b.ms);
    const mid = runs[runs.length >> 1] as (typeof runs)[number];
    const range = `${runs[0]?.ms.toFixed(0)}-${runs.at(-1)?.ms.toFixed(0)}`;
    console.log(`${m.padEnd(11)} ${staff.padStart(5)} ${String(mid.steps).padStart(9)} ${mid.ms.toFixed(1).padStart(11)} ${range.padStart(14)} ${mb(mid.payload).padStart(13)} ${mb(Math.max(...runs.map((r) => r.rss))).padStart(13)}`);
  }
}
