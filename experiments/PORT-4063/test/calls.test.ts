/** Provenance must survive every way data crosses a call boundary. */
import assert from "node:assert/strict";
import test from "node:test";
import { PAYROLL, loadContracts, payroll, payrollNames } from "../fixtures/scenarios.ts";
import { type Scenario, describeRoot, explainFailure, explainOutput, explainStorage, repair, rootKey } from "../src/index.ts";
import { newEngine } from "./engine.ts";

const engine = await newEngine();
const contracts = loadContracts();
const ME = "0x00000000000000000000000000000000000000ee";
const single = (code: string, data: string): Scenario =>
  ({ hardfork: "osaka", caller: ME, to: ME, data, value: 0n, gas: 1_000_000n, accounts: { [ME]: { code } } });
const word = (n: number): string => n.toString(16).padStart(64, "0");

test("a DELEGATECALL proxy gives the same answer as the contract behind it", () => {
  const o = { staff: 5, balance: 2_500n };
  const direct = payroll(engine, contracts, o);
  const impl = "0x1111111111111111111111111111111111111111";
  const proxy = `0x365f5f375f5f365f73${impl.slice(2)}5af43d5f5f3e6029573d5ffd5b3d5ff3`;
  const s: Scenario = {
    ...direct, accounts: { ...direct.accounts, [impl]: { code: contracts.Payroll.code }, [PAYROLL]: { ...direct.accounts[PAYROLL], code: proxy } },
  };
  const recording = engine.record(s);
  assert.equal(recording.output, engine.run(direct).output);
  const names = payrollNames(contracts, o);
  const fix = repair(engine, s, { allow: (r) => r.kind === "storage" });
  assert.equal(fix.fixed, true);
  assert.deepEqual(fix.edits.map((f) => `${describeRoot(recording.recorder, f.root, names)} ${f.to}`), ["Token.accounts[payer].amount 5010"]);
});

test("transient storage and a precompile keep the link to calldata", () => {
  // TSTORE(0, calldata[32]); mem[0] = TLOAD(0); STATICCALL(sha256, mem[0..32] -> mem[32..64]); return mem[32..64]
  const s = single("0x6020355f5d5f5c5f526020602060205f60025afa5060206020f3", `0x${word(7)}${word(9)}`);
  const recording = engine.record(s);
  assert.equal(recording.success, true);
  assert.notEqual(BigInt(recording.output), 0n);
  assert.deepEqual(explainOutput(recording.recorder, 0).roots.map(rootKey), ["calldata[32:64]"]);
});

test("a constructor argument is traced into the created contract's storage", () => {
  // Init code reads its appended argument with CODECOPY and stores it in slot 0.
  const s = single("0x6a6020600b5f395f515f55005f525f35602052602b60155ff05f5260205ff3", `0x${word(0xbeef)}`);
  const recording = engine.record(s);
  const created = `0x${recording.output.slice(26)}`;
  assert.notEqual(BigInt(created), 0n);
  assert.deepEqual(explainStorage(recording.recorder, created, `0x${word(0)}`)?.roots.map(rootKey), ["calldata[0:32]"]);
});

test("writes made by a reverted call are forgotten", () => {
  // Slot 0 is written in a self-call that then reverts; the outer frame reads the original value.
  // if (calldatasize) { SSTORE(0, calldata[0]); REVERT } else { CALL(self, 32 bytes of 0x01..); return SLOAD(0) }
  const outer = "7f" + "01".repeat(32) + "5f525f5f60205f5f305af1505f545f5260205ff3";
  const s = single(`0x3660${(4 + outer.length / 2).toString(16)}57${outer}5b5f355f555f5ffd`, "0x");
  const recording = engine.record({ ...s, accounts: { [ME]: { ...s.accounts[ME], storage: { [`0x${word(0)}`]: 42n } } } });
  assert.equal(BigInt(recording.output), 42n);
  assert.equal(recording.recorder.frames.length, 2);
  assert.equal(recording.recorder.frames[1]?.ok, false);
  assert.deepEqual(explainOutput(recording.recorder, 0).roots.map((r) => r.kind), ["storage"]);
});

test("a failed value transfer to an account without code is explained by the value", () => {
  // CALL(calldata-chosen value) from an empty account, then require(success).
  const s = single("0x5f5f5f5f5f3561bbbb5af115601157005b5f5ffd", `0x${word(5)}`);
  const recording = engine.record(s);
  assert.equal(recording.success, false);
  const why = explainFailure(engine, s, recording);
  assert.ok(why?.flips.some((f) => rootKey(f.root) === "calldata[0:32]" && f.to === 0n && f.effect === "succeeds"));
});
