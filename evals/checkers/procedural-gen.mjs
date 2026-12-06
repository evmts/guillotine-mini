#!/usr/bin/env node
import assert from "node:assert/strict";
import { generateSuite } from "../../scripts/bench-gen.mjs";

const a = generateSuite({ seed: 1337, count: 12, steps: 32 });
const b = generateSuite({ seed: 1337, count: 12, steps: 32 });
assert.deepEqual(a, b, "procedural generator must be strictly deterministic for same seed");
assert.equal(a.workloads.length, 12);
assert.equal(new Set(a.workloads.map((w) => w.family)).size, 6, "must cover all 6 stress families");
for (const w of a.workloads) {
  assert.equal(w.bytecode.startsWith("0x"), true);
  assert.equal(w.byte_length > 4, true);
}
