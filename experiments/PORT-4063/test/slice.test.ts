/**
 * Soundness by mutation: change bytes the slice says are irrelevant and the answer must not move.
 * Programs are random; the published EVM is the judge.
 */
import assert from "node:assert/strict";
import test from "node:test";
import { loadContracts, payroll } from "../fixtures/scenarios.ts";
import { type InputRoot, type Scenario, explainOutput, readRoot, rootKey, writeRoot } from "../src/index.ts";
import { newEngine } from "./engine.ts";

const engine = await newEngine();
const ME = "0x00000000000000000000000000000000000000ee";
const WORDS = 4;

function rng(seed: number): (n: number) => number {
  let x = seed | 1;
  return (n) => {
    x ^= x << 13; x ^= x >>> 17; x ^= x << 5;
    return (x >>> 0) % n;
  };
}
const byte = (n: number): string => n.toString(16).padStart(2, "0");

/** Straight-line and branching code over four calldata words, memory, storage and hashes. */
function randomProgram(r: (n: number) => number): string {
  let code = "";
  let depth = 0;
  const push = (n: number): void => { code += `60${byte(n)}`; depth++; };
  const value = (): void => {
    push([0, 32, 64, 96, 7, 33][r(6)] as number);
    code += ["35", "35", "51", "54"][r(4)];
  };
  for (let i = 0; i < 4; i++) value();
  for (let i = 0; i < 40; i++) {
    const pick = r(14);
    if (depth < 3 || (pick === 0 && depth < 12)) value();
    else if (pick === 1 && depth < 12) { code += byte(0x80 + r(depth)); depth++; }
    else if (pick === 2) code += byte(0x90 + r(depth - 1));
    else if (pick === 3) { push(8 * r(20) + (r(3) === 0 ? 3 : 0)); code += ["1b", "1c", "1d"][r(3)]; depth--; }
    else if (pick === 4) { code += `63${byte(r(2) * 255)}${byte(r(2) * 255)}00ff16`; }
    else if (pick === 5) { push(r(33)); code += ["1a", "0b"][r(2)]; depth--; }
    else if (pick === 6) { push(r(100)); code += ["52", "53", "55"][r(3)]; depth -= 2; }
    else if (pick === 7) { push(r(60)); push(r(40)); code += "20"; depth--; }
    else if (pick === 8) { push(r(40)); push(r(100)); push(r(100)); code += "5e"; depth -= 3; }
    else if (pick === 9) { push(r(60)); push(r(140)); push(r(100)); code += "37"; depth -= 3; }
    // Input-dependent address: load from memory or calldata at (top & 0x60).
    else if (pick === 10) code += `606016${["51", "35"][r(2)]}`;
    else if (pick === 11) { push(1 << r(8)); code += ["04", "02", "06"][r(3)]; code += "19"; depth--; }
    else { code += byte([0x01, 0x02, 0x03, 0x04, 0x06, 0x0a, 0x10, 0x11, 0x12, 0x14, 0x16, 0x17, 0x18][r(13)] as number); depth--; }
    if (code.length > 420) break;
  }
  // A guarded store that the result then reads: only one arm writes, so control matters.
  if (depth >= 3) {
    // Branch on one bit so that both arms are common.
    code += "600116";
    const at = code.length / 2;
    code += `60${byte(at + 8)}5760076040525b60405118`;
    depth--;
  }
  return `0x${code}5f5260205ff3`;
}

function scenario(code: string, r: (n: number) => number): Scenario {
  const small = r(2) === 0;
  const data = Array.from({ length: WORDS * 32 }, (_, i) => byte(small && i % 32 < 31 ? 0 : r(4) === 0 ? 0 : r(256))).join("");
  return { hardfork: "osaka", caller: ME, to: ME, data: `0x${data}`, value: 0n, gas: 10_000_000n, accounts: { [ME]: { code } } };
}
const covers = (roots: ReadonlyArray<InputRoot>, at: number): boolean =>
  roots.some((x) => x.kind === "calldata" && at >= x.start && at < x.start + x.len);

interface Tally { programs: number; irrelevant: number; violations: number; relevant: number; moved: number }

function fuzz(count: number, steering: boolean, addresses: boolean): Tally {
  const t: Tally = { programs: 0, irrelevant: 0, violations: 0, relevant: 0, moved: 0 };
  for (let seed = 1; t.programs < count && seed < count * 20; seed++) {
    const r = rng(seed * 7919);
    const s = scenario(randomProgram(r), r);
    const before = engine.record(s);
    if (!before.success || before.output.length !== 66) continue;
    t.programs++;
    const { roots } = addresses ? explainOutput(before.recorder, 0, steering) : { roots: [] as InputRoot[] };
    for (let at = 0; at < WORDS * 32; at++) {
      const root: InputRoot = { kind: "calldata", start: at, len: 1 };
      const old = readRoot(s, root) as bigint;
      const after = engine.run(writeRoot(s, root, old ^ BigInt(1 + r(255))));
      const moved = after.output !== before.output || !after.success;
      if (covers(roots, at)) { t.relevant++; if (moved) t.moved++; }
      else { t.irrelevant++; if (moved) t.violations++; }
    }
  }
  return t;
}

test("bytes outside the steering slice never change the output", (ctx) => {
  const t = fuzz(400, true, true);
  ctx.diagnostic(JSON.stringify(t));
  assert.equal(t.programs, 400);
  assert.ok(t.irrelevant > 5_000);
  assert.equal(t.violations, 0);
});

test("negative control: ignoring control flow, then ignoring everything, is caught", (ctx) => {
  const data = fuzz(400, false, true);
  const none = fuzz(400, false, false);
  ctx.diagnostic(`data only ${JSON.stringify(data)}; empty slice ${JSON.stringify(none)}`);
  assert.ok(data.violations > 0);
  assert.ok(none.violations > data.violations);
});

test("compiled Solidity: inputs outside the slice never change the return value", (ctx) => {
  const contracts = loadContracts();
  let checked = 0;
  for (let seed = 1; seed <= 12; seed++) {
    const r = rng(seed * 104729);
    const s = payroll(engine, contracts, { staff: 1 + r(4), pay: () => BigInt(r(50_000)), feeBps: BigInt(r(300)) });
    const before = engine.record(s);
    const { roots } = explainOutput(before.recorder, 0, true);
    const keys = new Set(roots.map(rootKey));
    assert.ok(keys.size > 5);
    for (let at = 0; at < (s.data.length - 2) / 2; at++) {
      if (covers(roots, at)) continue;
      const root: InputRoot = { kind: "calldata", start: at, len: 1 };
      const after = engine.run(writeRoot(s, root, (readRoot(s, root) as bigint) ^ 1n));
      assert.equal(after.output, before.output, `calldata byte ${at}`);
      checked++;
    }
    for (const address of Object.keys(s.accounts)) for (const slot of Object.keys(s.accounts[address]?.storage ?? {})) {
      for (let b = 0; b < 32; b++) {
        if (roots.some((x) => x.kind === "storage" && x.address === address && x.slot === slot && b >= x.byte && b < x.byte + x.len)) continue;
        const root: InputRoot = { kind: "storage", address, slot, byte: b, len: 1, slotNode: 0 };
        const after = engine.run(writeRoot(s, root, (readRoot(s, root) as bigint) ^ 1n));
        assert.equal(after.output, before.output, `${rootKey(root)}`);
        checked++;
      }
    }
  }
  ctx.diagnostic(`${checked} irrelevant bytes mutated`);
  assert.ok(checked > 100);
});
