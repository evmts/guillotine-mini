#!/usr/bin/env node
import { cases, dir } from "./suite.mjs";
import path from "node:path";
import { spawnSync } from "node:child_process";

const repoRoot = path.resolve(dir, "..");
const selfCheck = process.argv.includes("--self-check");

let passed = 0;
for (const rec of cases) {
  const t0 = Date.now();
  const res = spawnSync(process.execPath, [path.join(dir, rec.checker), ...(selfCheck ? ["--self-check"] : [])], {
    cwd: repoRoot,
    encoding: "utf8",
    timeout: 30_000,
  });
  const dt = Date.now() - t0;
  if (res.status === 0) {
    passed += 1;
    console.log(`PASS ${rec.id} (${dt}ms)`);
  } else {
    console.error(`FAIL ${rec.id} (${dt}ms): ${(res.stderr || res.stdout).trim()}`);
  }
}
const pct = ((passed / cases.length) * 100).toFixed(1);
console.log(`\nguillotine-mini agent evals: ${passed}/${cases.length} passed (${pct}%)`);
if (passed !== cases.length) process.exit(1);
