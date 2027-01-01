/** The recorder must agree with the EVM's own EIP-3155 trace, and refuse to run when it cannot. */
import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";
import { createEvm } from "@tevm/guillotine-mini";
import { loadContracts, payroll } from "../fixtures/scenarios.ts";
import { Recorder } from "../src/recorder.ts";
import type { Scenario } from "../src/index.ts";
import { WASM_PATH, newEngine } from "./engine.ts";

const engine = await newEngine();
const contracts = loadContracts();
type Row = { op: number; pc: number; gas: string; depth: number; stack: string[] };

async function officialTrace(s: Scenario): Promise<Row[]> {
  const evm = await createEvm({ wasm: fs.readFileSync(WASM_PATH), hardfork: s.hardfork, blockContext: { timestamp: s.block?.timestamp ?? 1n } });
  type H = `0x${string}`;
  for (const [a, acc] of Object.entries(s.accounts)) {
    if (acc.code) evm.setCode(a as H, acc.code as H);
    for (const [k, v] of Object.entries(acc.storage ?? {})) evm.setStorage(a as H, k as H, v);
  }
  const { steps } = await evm.trace({ to: s.to as H, caller: s.caller as H, data: s.data as H, gas: s.gas });
  return steps as unknown as Row[];
}

for (const [name, options] of Object.entries({
  success: { staff: 4 }, "reverted child": { staff: 6, balance: 3000n }, "swallowed revert": { staff: 4, frozen: 2, quiet: true }, "out of gas": { staff: 4, gas: 90_000n },
})) {
  test(`every step matches the EIP-3155 trace: ${name}`, async () => {
    const s = payroll(engine, contracts, options);
    const trace = await officialTrace(s);
    const { recorder } = engine.record(s);
    const g = recorder.graph;
    assert.equal(g.steps, trace.length);
    let values = 0;
    for (let i = 0; i < trace.length; i++) {
      const row = trace[i] as Row;
      assert.equal(g.stepOp[i], row.op, `op at ${i}`);
      assert.equal(g.stepPc[i], row.pc, `pc at ${i}`);
      assert.equal(g.stepGas[i], Number(row.gas), `gas at ${i}`);
      const next = trace[i + 1];
      const node = g.stepNode[i] as number;
      const pushes = row.op !== 0x55 && row.op !== 0x57 && row.op !== 0x56;
      if (node > 0 && pushes && next && next.depth === row.depth && row.op < 0xf0) {
        assert.equal(g.big(node), BigInt(next.stack.at(-1) as string), `value at ${i}`);
        values++;
      }
    }
    assert.ok(values > 300, `only ${values} values compared`);
    for (const at of [0, trace.length >> 1, trace.length - 1]) {
      assert.deepEqual(engine.stateAt(s, at).stack, (trace[at] as Row).stack);
    }
  });
}

test("recording does not change the result", () => {
  const s = payroll(engine, contracts, { staff: 5, balance: 4000n });
  const { success, output, gasUsed } = engine.record(s);
  assert.deepEqual({ success, output, gasUsed }, engine.run(s));
});

test("negative control: a wrong frame layout stops the recorder", () => {
  const s = payroll(engine, contracts, { staff: 1 });
  const wrong = new Recorder(engine.memory, { ...engine.layout, stackLen: engine.layout.stackLen + 4 }, 4);
  type Internals = { execute(s: Scenario, cb: Recorder["onOpcode"]): unknown };
  (engine as unknown as Internals).execute(s, wrong.onOpcode);
  assert.match(wrong.fault ?? "", /desync/);
});
