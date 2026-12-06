#!/usr/bin/env node
import assert from "node:assert/strict";
import { compareMicroarchReports } from "../../scripts/arch-profile.mjs";

const base = {
  benchmarks: [
    { name: "branch/evm_jumpi_predictable", p50_ns: 50_000, samples_ns: [49800, 50100, 49900, 50000, 50200, 49950, 50050, 50000] },
    { name: "branch/evm_jumpi_chaotic", p50_ns: 75_000, samples_ns: [74800, 75100, 74900, 75000, 75200, 74950, 75050, 75000] },
  ],
};
const cand = {
  benchmarks: [
    { name: "branch/evm_jumpi_predictable", p50_ns: 50_100, samples_ns: [49900, 50200, 50000, 50100, 50200, 50000, 50100, 50050] },
    { name: "branch/evm_jumpi_chaotic", p50_ns: 112_000, samples_ns: [111000, 112500, 111800, 112200, 112000, 111500, 112800, 112100] },
  ],
};
const cmp = compareMicroarchReports(base, cand, { maxRegressionPct: 8 });
assert.equal(
  cmp.regressions.some((r) => (typeof r === "string" ? r.includes("branch/evm_jumpi_chaotic") : r.name === "branch/evm_jumpi_chaotic")),
  true,
  "must flag chaotic JUMPI branch regression"
);
