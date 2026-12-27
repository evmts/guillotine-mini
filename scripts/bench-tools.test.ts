import { test, expect } from "bun:test";
import { copyFileSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawnSync } from "node:child_process";
import { TsBenchSuite } from "./bench-ts-utils";

function fixture(run: (dir: string) => void) {
  const dir = mkdtempSync(join(tmpdir(), "bench tools #"));
  try {
    run(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

function cli(cwd: string, script: string, ...args: string[]) {
  return spawnSync(script.endsWith(".ts") ? "bun" : "node", [join(import.meta.dir, script), ...args], {
    cwd, encoding: "utf8",
  });
}

test("Node entry points work under paths containing spaces and #", () => fixture((dir) => {
  for (const name of ["arch-profile.mjs", "bench-gen.mjs"]) {
    copyFileSync(join(import.meta.dir, name), join(dir, name));
  }
  const help = spawnSync("node", ["arch-profile.mjs", "--help"], { cwd: dir, encoding: "utf8" });
  expect(help.stdout).toContain("scripts/arch-profile.mjs");
  const generated = spawnSync("node", ["bench-gen.mjs", "--count", "2"], { cwd: dir, encoding: "utf8" });
  expect(JSON.parse(generated.stdout).workloads).toHaveLength(2);
}));

test("comparison requires usable measurements for every baseline benchmark", () => fixture((dir) => {
  const a = { name: "a", p50_ns: 100 };
  const b = { name: "b", p50_ns: 200 };
  const compare = (rows: unknown[]) => {
    writeFileSync(join(dir, "candidate.json"), JSON.stringify({ benchmarks: rows }));
    return cli(dir, "arch-profile.mjs", "compare", "base.json", "candidate.json");
  };
  writeFileSync(join(dir, "base.json"), JSON.stringify({ benchmarks: [a, b] }));
  expect(compare([b, a, { ...a, name: "new" }]).status).toBe(0);
  expect(compare([a, { ...b, p50_ns: 300 }]).status).toBe(1);
  expect(compare([]).status).toBe(1);
  expect(compare([a]).stderr).toContain("missing benchmark: b");
  expect(compare([a, { name: "b" }]).status).toBe(1);
  expect(compare([a, { ...b, samples_ns: [null] }]).status).toBe(1);
  expect(compare([a, b, b]).status).toBe(1);
  writeFileSync(join(dir, "base.json"), JSON.stringify({ benchmarks: [] }));
  expect(compare([a]).status).toBe(1);
}));

test("a stripped binary or unrelated symbols cannot pass the static gate", () => fixture((dir) => {
  const run = (symbol: string, flag: string) => {
    writeFileSync(join(dir, "asm.txt"), `00001000 <${symbol}>:\n1000: ret\n`);
    return cli(dir, "arch-profile.mjs", "static", "--disasm", "asm.txt", "--no-mca", flag, "base.json");
  };
  expect(run("Frame.run", "--write-baseline").status).toBe(0);
  expect(run("other", "--baseline").status).toBe(1);
  expect(run("Frame.unrelated", "--baseline").status).toBe(1);
  expect(run("other", "--write-baseline").status).toBe(1);
  expect(run("Frame.run", "--baseline").status).toBe(0);
}));

test("missing summary baselines fail even without local results", () => fixture((dir) => {
  expect(cli(dir, "bench-summary.ts", "--baseline", "absent.json").status).toBe(1);
  expect(cli(dir, "bench-summary.ts", "--baseline").status).toBe(1);
}));

test("fractional nanoseconds survive recording and comparison", () => fixture((dir) => {
  const previous = process.env.BENCH_JSON_OUT;
  try {
    const suite = new TsBenchSuite("fixture");
    suite.record("fast", 1_000_000, 1_990_000);
    process.env.BENCH_JSON_OUT = join(dir, "current.json");
    suite.finish();
    expect(cli(dir, "bench-summary.ts", "--dir", ".", "--save", "base.json").status).toBe(0);
    const next = new TsBenchSuite("fixture");
    next.record("fast", 1_000_000, 2_010_000);
    next.finish();
    const report = cli(dir, "bench-summary.ts", "--dir", ".", "--baseline", "base.json");
    expect(report.stdout).toContain("(~same)");
  } finally {
    if (previous === undefined) delete process.env.BENCH_JSON_OUT;
    else process.env.BENCH_JSON_OUT = previous;
  }
}));
