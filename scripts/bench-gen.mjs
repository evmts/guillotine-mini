#!/usr/bin/env node
/**
 * Deterministic procedural EVM bytecode stress generator for guillotine-mini.
 *
 * Generates seeded worst-case microarchitectural bytecodes across 6 stress families:
 *   - chaotic-jumpi        : 50/50 seeded JUMPI stressing branch predictor
 *   - polymorphic-dispatch : pseudo-random multi-opcode stream stressing BTB indirect branches
 *   - cache-thrash-memory  : random MSTORE/MLOAD pairs within a 16 KiB window
 *   - zipf-storage         : Zipf-distributed SLOAD/SSTORE working sets
 *   - icache-bloat-blocks  : wide diverse opcode basic blocks stressing L1i cache
 *   - crypto-mix           : chained KECCAK256 over one memory word
 *
 * Usage:
 *   node scripts/bench-gen.mjs --seed 1337 --count 12 --out /tmp/gm-workloads.json
 */

import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const FAMILIES = [
  "chaotic-jumpi",
  "polymorphic-dispatch",
  "cache-thrash-memory",
  "zipf-storage",
  "icache-bloat-blocks",
  "crypto-mix",
];

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function genFamily(family, rng, steps) {
  const bytes = [];
  if (family === "chaotic-jumpi") {
    for (let i = 0; i < steps; i++) {
      const cond = rng() < 0.5 ? 1 : 0;
      const target = bytes.length + 9;
      bytes.push(0x60, cond, 0x61, (target >> 8) & 0xff, target & 0xff, 0x57, 0x60, 0x01, 0x50, 0x5b, 0x60, 0x02, 0x50);
    }
    bytes.push(0x00);
  } else if (family === "polymorphic-dispatch") {
    bytes.push(0x60, 0x07, 0x60, 0x05);
    const ops = [0x01, 0x02, 0x03, 0x10, 0x11, 0x14, 0x16, 0x17, 0x18];
    for (let i = 0; i < steps; i++) {
      bytes.push(0x80, ops[Math.floor(rng() * ops.length)]);
    }
    bytes.push(0x50, 0x50, 0x00);
  } else if (family === "cache-thrash-memory") {
    for (let i = 0; i < Math.min(steps, 128); i++) {
      const off = (Math.floor(rng() * 512) * 32) & 0xffff;
      bytes.push(0x60, (i + 1) & 0xff, 0x61, (off >> 8) & 0xff, off & 0xff, 0x52);
      bytes.push(0x61, (off >> 8) & 0xff, off & 0xff, 0x51, 0x50);
    }
    bytes.push(0x00);
  } else if (family === "zipf-storage") {
    for (let i = 0; i < Math.min(steps, 96); i++) {
      const r = rng();
      const slot = r < 0.5 ? (i & 3) : r < 0.85 ? (Math.floor(rng() * 32) + 4) : (Math.floor(rng() * 256) + 36);
      bytes.push(0x61, (slot >> 8) & 0xff, slot & 0xff, 0x54, 0x60, 0x01, 0x01, 0x61, (slot >> 8) & 0xff, slot & 0xff, 0x55);
    }
    bytes.push(0x00);
  } else if (family === "icache-bloat-blocks") {
    bytes.push(0x60, 0x03, 0x60, 0x09, 0x60, 0x05);
    const ops = [0x01, 0x02, 0x03, 0x04, 0x06, 0x08, 0x09, 0x10, 0x11, 0x16, 0x17, 0x18, 0x1b, 0x1c];
    for (let i = 0; i < steps; i++) {
      const op = ops[Math.floor(rng() * ops.length)];
      if (op === 0x08 || op === 0x09) {
        bytes.push(0x82, 0x82, 0x82, op, 0x50);
      } else {
        bytes.push(0x81, 0x81, op, 0x50);
      }
    }
    bytes.push(0x00);
  } else {
    // crypto-mix
    bytes.push(0x60, 0x2a, 0x60, 0x00, 0x52);
    for (let i = 0; i < Math.min(steps, 64); i++) {
      bytes.push(0x60, 0x20, 0x60, 0x00, 0x20, 0x60, 0x00, 0x52);
    }
    bytes.push(0x00);
  }
  return "0x" + Buffer.from(bytes).toString("hex");
}

export function generateSuite({ seed = 42, count = 12, steps = 64 } = {}) {
  const rng = mulberry32(seed);
  const workloads = [];
  for (let i = 0; i < count; i++) {
    const family = FAMILIES[i % FAMILIES.length];
    const bytecode = genFamily(family, rng, steps);
    workloads.push({
      id: `${family}-${String(i).padStart(2, "0")}`,
      family,
      seed,
      index: i,
      byte_length: (bytecode.length - 2) / 2,
      bytecode,
    });
  }
  return { schema: "guillotine-mini-bench-gen.v1", seed, count, steps, families: FAMILIES, workloads };
}

const entry = process.argv[1];
if (import.meta.main ?? (entry && fs.existsSync(entry) && import.meta.url === pathToFileURL(fs.realpathSync(entry)).href)) {
  let seed = 42;
  let count = 12;
  let steps = 64;
  let out = null;
  for (let i = 2; i < process.argv.length; i++) {
    const a = process.argv[i];
    if (a === "--seed") seed = Number(process.argv[++i]);
    else if (a === "--count") count = Number(process.argv[++i]);
    else if (a === "--steps") steps = Number(process.argv[++i]);
    else if (a === "--out") out = process.argv[++i];
  }
  const suite = generateSuite({ seed, count, steps });
  const text = JSON.stringify(suite, null, 2) + "\n";
  if (out) {
    fs.mkdirSync(path.dirname(out), { recursive: true });
    fs.writeFileSync(out, text);
    console.log(`bench-gen: wrote ${suite.workloads.length} workloads across ${FAMILIES.length} families to ${out}`);
  } else {
    process.stdout.write(text);
  }
}
