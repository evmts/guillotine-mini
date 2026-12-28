#!/usr/bin/env node
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";

const lint = spawnSync(process.execPath, ["scripts/observability-lint.mjs", "--stats"], { encoding: "utf8" });
assert.equal(lint.status, 0, `observability-lint failed: ${lint.stdout}\n${lint.stderr}`);
const doc = spawnSync("bash", ["scripts/agent-env.sh", "--doctor"], { encoding: "utf8" });
assert.equal(doc.status, 0, `agent-env --doctor failed: ${doc.stderr}`);
const doctor = JSON.parse(doc.stdout);
assert.equal(doctor.pinned_zig, "0.17.1", "agent-env must track the repository Zig pin");
assert.equal(doctor.zig_version, doctor.pinned_zig, "agent-env must resolve the pinned Zig executable");
assert.equal(doctor.zig_match, true);
