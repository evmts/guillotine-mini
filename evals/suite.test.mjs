import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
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
