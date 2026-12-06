#!/usr/bin/env node
/**
 * Agent DevX & Observability Linter for evmts/guillotine-mini.
 * Checks microarch regression guards, Smithers cache hygiene, PR workflow
 * concurrency cancellation, and AGENTS.md command drift.
 */
import fs from "node:fs";
import path from "node:path";

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), "..");

export function checkMicroarchGuards(root) {
  const issues = [];
  const p = path.join(root, "src/bench_microarch.zig");
  if (!fs.existsSync(p)) return ["missing src/bench_microarch.zig"];
  const text = fs.readFileSync(p, "utf8");
  for (const m of ["hot_struct_budgets", "@compileError", "branch/jumpdest_chaotic"]) {
    if (!text.includes(m)) issues.push(`src/bench_microarch.zig missing guard marker: ${m}`);
  }
  if (!fs.existsSync(path.join(root, "src/pmu.zig"))) issues.push("missing src/pmu.zig");
  return issues;
}

export function checkWorkflowHygiene(root) {
  const issues = [];
  const wfDir = path.join(root, ".github/workflows");
  if (!fs.existsSync(wfDir)) return issues;
  for (const f of fs.readdirSync(wfDir).filter((n) => n.endsWith(".yml")).sort()) {
    const text = fs.readFileSync(path.join(wfDir, f), "utf8");
    if (text.includes("pull_request:") && !text.includes("concurrency:")) {
      issues.push(`.github/workflows/${f}: PR workflow missing concurrency cancel-in-progress group`);
    }
  }
  return issues;
}

export function checkSmithersHygiene(root) {
  const issues = [];
  const ws = path.join(root, ".smithers/WORKSPACE.ts");
  if (fs.existsSync(ws)) {
    const text = fs.readFileSync(ws, "utf8");
    if (!text.includes(".zig-cache")) issues.push(".smithers/WORKSPACE.ts missing .zig-cache prune/hostDir");
  }
  const pkg = path.join(root, "PACKAGE.ts");
  if (fs.existsSync(pkg)) {
    const text = fs.readFileSync(pkg, "utf8");
    if (text.includes("GITHUB_RUN_ID") || text.includes("Date.now(")) {
      issues.push("PACKAGE.ts contains volatile cache-buster");
    }
  }
  return issues;
}

export function checkDocsDrift(root) {
  const issues = [];
  const ag = path.join(root, "AGENTS.md");
  if (!fs.existsSync(ag)) return ["missing AGENTS.md"];
  const text = fs.readFileSync(ag, "utf8");
  for (const m of text.matchAll(/`(?:(?:node|sh|bash|bun)\s+)?((?:scripts|\.smithers\/scripts)\/[A-Za-z0-9._/-]+)(?:\s[^`]*)?`/g)) {
    const rel = m[1];
    if (rel.includes("*") || rel.includes("<")) continue;
    if (!fs.existsSync(path.join(root, rel))) issues.push(`AGENTS.md references missing script: ${rel}`);
  }
  return issues;
}

export function runAll(root = ROOT) {
  const checks = {
    microarch_guards: checkMicroarchGuards(root),
    smithers_hygiene: checkSmithersHygiene(root),
    workflow_hygiene: checkWorkflowHygiene(root),
    docs_command_drift: checkDocsDrift(root),
  };
  const total_issues = Object.values(checks).reduce((a, b) => a + b.length, 0);
  return { schema_version: "observability-lint.v1", ok: total_issues === 0, total_issues, checks };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const rep = runAll(ROOT);
  const stats = process.argv.includes("--stats");
  if (stats || !rep.ok) {
    for (const [k, v] of Object.entries(rep.checks)) {
      console.log(`  [${v.length === 0 ? "PASS" : `FAIL (${v.length})`}] ${k}`);
      for (const i of v) console.log(`      - ${i}`);
    }
  }
  if (!rep.ok) process.exit(1);
  console.log("observability-lint: all guillotine-mini DevX & observability gates passed");
}
