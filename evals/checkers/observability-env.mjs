#!/usr/bin/env node
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";

const lint = spawnSync(process.execPath, ["scripts/observability-lint.mjs", "--stats"], { encoding: "utf8" });
assert.equal(lint.status, 0, `observability-lint failed: ${lint.stdout}\n${lint.stderr}`);
const doc = spawnSync("bash", ["scripts/agent-env.sh", "--doctor"], { encoding: "utf8" });
assert.equal(doc.status, 0, `agent-env --doctor failed: ${doc.stderr}`);

// A pin printed by the doctor alone says nothing about the active executable.
const manifest = readFileSync(new URL("../../build.zig.zon", import.meta.url), "utf8");
const pin = /^\s*\.minimum_zig_version\s*=\s*"([^"]+)"/m.exec(manifest)?.[1];
assert.ok(pin, "build.zig.zon must declare the Zig version");
const report = JSON.parse(doc.stdout);
assert.equal(report.pinned_zig, pin, "agent-env and the build must agree on Zig");
assert.equal(report.zig_version, pin, "the active Zig must match the build");
assert.equal(report.zig_match, true, "agent-env must confirm the active Zig");
