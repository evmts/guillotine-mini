#!/usr/bin/env node
import assert from "node:assert/strict";
import { compareMicroarchReports } from "../../scripts/arch-profile.mjs";

const base = {
  benchmarks: [
    { name: "cache/storage_l1_64", p50_ns: 40_000, samples_ns: [39800, 40100, 39900, 40000, 40200, 39700, 40150, 39950] },
    { name: "cache/storage_l3_32768", p50_ns: 80_000, samples_ns: [79800, 80100, 79900, 80000, 80200, 79700, 80150, 79950] },
  ],
};
const cand = {
  benchmarks: [
    { name: "cache/storage_l1_64", p50_ns: 40_100, samples_ns: [39900, 40200, 40000, 40100, 40300, 39800, 40100, 40050] },
    { name: "cache/storage_l3_32768", p50_ns: 135_000, samples_ns: [134000, 136000, 135000, 135500, 134500, 136200, 134800, 135100] },
  ],
};
const cmp = compareMicroarchReports(base, cand, { maxRegressionPct: 8 });
assert.equal(cmp.regressions.length >= 1, true, "must flag confirmed L3 storage cache-knee regression");
assert.equal(
  cmp.regressions.some((r) => (typeof r === "string" ? r.includes("cache/storage_l3_32768") : r.name === "cache/storage_l3_32768")),
  true
);
