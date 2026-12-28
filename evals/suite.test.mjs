import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";

test("the validator and runner reject incomplete suites before invoking any checker", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "mini-evals-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const commands = ["validate-suite.mjs", "runner.mjs"];
  for (const name of [...commands, "suite.mjs"]) {
    const src = new URL(name, import.meta.url);
    if (existsSync(src)) copyFileSync(src, path.join(dir, name));
  }
  const marker = path.join(dir, "checked");
  writeFileSync(path.join(dir, "check.mjs"), `import fs from "node:fs"; fs.writeFileSync(${JSON.stringify(marker)}, "ok")`);
  const row = JSON.stringify({ id: "sample", category: "devx", prompt: "check", checker: "check.mjs" });
  for (const file of commands) {
    const run = (suite) => {
      writeFileSync(path.join(dir, "suite.jsonl"), suite);
      return spawnSync(process.execPath, [path.join(dir, file), "--self-check"], { encoding: "utf8" });
    };
    for (const [suite, message] of [[" \n", /empty/], [row + "\n" + row, /duplicate id/]]) {
      const result = run(suite);
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, message);
      assert.equal(existsSync(marker), false);
    }
    assert.equal(run(row).status, 0);
  }
  assert.ok(existsSync(marker));
});

test("observability checks the declared and running versions against an independent manifest", (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "mini-doctor-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const checker = path.join(dir, "evals/checkers/observability-env.mjs");
  mkdirSync(path.dirname(checker), { recursive: true });
  mkdirSync(path.join(dir, "scripts"));
  copyFileSync(new URL("checkers/observability-env.mjs", import.meta.url), checker);
  writeFileSync(path.join(dir, "scripts/observability-lint.mjs"), "");
  writeFileSync(path.join(dir, "scripts/agent-env.sh"), 'printf "%s" "$DOCTOR_JSON"\n');
  const run = (report) => spawnSync(process.execPath, [checker], {
    cwd: dir, encoding: "utf8", env: { PATH: process.env.PATH, DOCTOR_JSON: JSON.stringify(report) },
  });
  // A future version should pass without editing the checker.
  const ok = { pinned_zig: "0.18.0", zig_version: "0.18.0", zig_match: true };
  const manifest = path.join(dir, "build.zig.zon");
  writeFileSync(manifest, '.{\n  .minimum_zig_version = "0.18.0",\n}\n');
  const pass = run(ok);
  assert.equal(pass.status, 0, pass.stderr);
  for (const [overrides, message] of [
    [{ pinned_zig: "0.17.1" }, /agent-env and the build/],
    [{ zig_version: "0.17.1" }, /active Zig must match/],
    [{ zig_match: false }, /agent-env must confirm/],
    [{ zig_match: "true" }, /agent-env must confirm/],
  ]) {
    const result = run({ ...ok, ...overrides });
    assert.equal(result.status, 1);
    assert.match(result.stderr, message);
  }
  writeFileSync(manifest, '.{\n  // .minimum_zig_version = "0.18.0",\n}\n');
  assert.match(run(ok).stderr, /must declare the Zig version/);
});
