/** Planted failures: the tool must name the planted input and compute the exact repair. */
import assert from "node:assert/strict";
import test from "node:test";
import { type StateProvider, hexToBytes } from "@tevm/guillotine-mini";
import { type PayrollOptions, PAYER, loadContracts, payroll, payrollNames } from "../fixtures/scenarios.ts";
import { type InputRoot, RemoteState, type Scenario, describeRoot, explainFailure, repair, rootKey, writeRoot } from "../src/index.ts";
import { newEngine } from "./engine.ts";

const engine = await newEngine();
const contracts = loadContracts();
const stateOnly = (r: InputRoot): boolean => r.kind === "storage" || (r.kind === "env" && r.name === "gas");

function solve(o: PayrollOptions): { edits: string[]; fixed: boolean; why: ReturnType<typeof explainFailure>; names: (r: InputRoot) => string } {
  const s = payroll(engine, contracts, o);
  const recording = engine.record(s);
  assert.equal(recording.success, false);
  const names = (r: InputRoot): string => describeRoot(recording.recorder, r, payrollNames(contracts, o));
  const fix = repair(engine, s, { allow: stateOnly });
  return { fixed: fix.fixed, edits: fix.edits.map((f) => `${names(f.root)}: ${f.from} -> ${f.to}`), why: explainFailure(engine, s, recording), names };
}
const due = (pay: bigint[], bps: bigint): bigint => pay.reduce((n, p) => n + p + (p * bps) / 10_000n, 0n);

test("a frozen account inside a packed slot is found and named", () => {
  const r = solve({ staff: 10, frozen: 6 });
  assert.deepEqual(r.edits, ["Token.accounts[staff[6]].frozen: 1 -> 0"]);
  assert.ok(r.why?.flips.some((f) => r.names(f.root) === "staff[6]"));
});

test("a failure hidden by try/catch is still traced to its cause", () => {
  const r = solve({ staff: 10, balance: 5_000n, quiet: true });
  assert.deepEqual(r.edits, ["Token.accounts[payer].amount: 5000 -> 10000"]);
});

test("two independent shortfalls are both repaired, each to its minimum", () => {
  const r = solve({ staff: 10, balance: 5_000n, allowance: 3_000n });
  assert.deepEqual(r.edits.sort(), ["Token.accounts[payer].amount: 5000 -> 10020", "Token.allowance[payer][Payroll]: 3000 -> 10020"]);
});

test("an expired deadline has two verified fixes", () => {
  const r = solve({ staff: 2, deadline: 5n });
  const fixes = r.why?.flips.map((f) => `${r.names(f.root)} ${f.to} ${f.effect}`).sort();
  assert.deepEqual(fixes, ["block.timestamp 5 succeeds", "deadline 1800000000 succeeds"]);
});

test("out of gas reports the exact minimum gas limit", () => {
  const s = payroll(engine, contracts, { staff: 5, gas: 200_000n });
  const fix = repair(engine, s, { allow: stateOnly });
  const [edit] = fix.edits;
  assert.ok(edit && edit.to > 200_000n);
  assert.equal(engine.run({ ...s, gas: edit.to }).success, true);
  assert.equal(engine.run({ ...s, gas: edit.to - 1n }).success, false);
});

test("random shortfalls match the closed-form minimum", (ctx) => {
  let seed = 4063;
  const next = (n: number): number => (seed = (seed * 48271) % 2147483647) % n;
  const cases = 40;
  let exact = 0;
  for (let c = 0; c < cases; c++) {
    const staff = 1 + next(12);
    const pay = Array.from({ length: staff }, () => BigInt(1 + next(1_000_000)));
    const feeBps = BigInt(next(500));
    const need = due(pay, feeBps);
    const have = BigInt(next(Number(need)));
    const field = next(2) === 0 ? "balance" : "allowance";
    const r = solve({ staff, pay: (i) => pay[i] as bigint, feeBps, [field]: have });
    const label = field === "balance" ? "Token.accounts[payer].amount" : "Token.allowance[payer][Payroll]";
    if (r.fixed && r.edits.length === 1 && r.edits[0] === `${label}: ${have} -> ${need}`) exact++;
    else ctx.diagnostic(`${field} staff=${staff} have=${have} need=${need}: ${r.edits.join("; ")}`);
  }
  ctx.diagnostic(`${exact}/${cases} exact`);
  assert.equal(exact, cases);
});

test("every reported flip has a neighbour that does not work", () => {
  const s = payroll(engine, contracts, { staff: 6, balance: 2_500n });
  const why = explainFailure(engine, s, engine.record(s));
  const wins = why?.flips.filter((f) => f.effect === "succeeds") ?? [];
  assert.ok(wins.length > 0);
  for (const f of wins) {
    assert.equal(engine.run(f.scenario).success, true);
    assert.equal(engine.run(writeRoot(s, f.root, f.to > f.from ? f.to - 1n : f.to + 1n)).success, false);
  }
});

test("negative controls: success has no cause, and an unfixable revert claims no fix", () => {
  const ok = payroll(engine, contracts, { staff: 2 });
  assert.equal(explainFailure(engine, ok, engine.record(ok)), null);
  const me = PAYER;
  const always = { ...ok, to: me, accounts: { [me]: { code: "0x5f355f525f5ffd" } } };
  const why = explainFailure(engine, always, engine.record(always));
  assert.equal(why?.flips.length, 0);
  assert.equal(repair(engine, always).fixed, false);
});

const mockRpc = (s: Scenario): StateProvider => ({
  getStorageAt: (a, k) => Promise.resolve(`0x${(s.accounts[a]?.storage?.[k] ?? 0n).toString(16)}` as const),
  getBalance: (a) => Promise.resolve(s.accounts[a]?.balance ?? 0n),
  getCode: (a) => Promise.resolve(hexToBytes(s.accounts[a]?.code ?? "0x")),
  getTransactionCount: (a) => Promise.resolve(s.accounts[a]?.nonce ?? 0n),
});

test("remote state: answers match the full state, including state only a fix would touch", async () => {
  for (const o of [{ staff: 3, balance: 1_500n }, { staff: 3, deadline: 5n }, { staff: 5, frozen: 2 }] satisfies PayrollOptions[]) {
    const s = payroll(engine, contracts, o);
    const { accounts: _hidden, ...call } = s;
    const remote = new RemoteState(engine, mockRpc(s));
    const captured = await remote.capture(call);
    const local = explainFailure(engine, s, engine.record(s));
    const { why } = await remote.explain(captured);
    const shape = (e: typeof why): unknown => e?.flips.map((f) => [rootKey(f.root), f.to, f.effect]);
    assert.deepEqual(shape(why), shape(local));
    const { fix } = await remote.repair(captured, { allow: (r) => r.kind !== "calldata" });
    assert.equal(fix.fixed, true);
    assert.equal(engine.run({ ...s, block: fix.scenario.block ?? {}, accounts: { ...s.accounts, ...fix.scenario.accounts } }).success, true);
  }
});

test("remote state arrives in a few parallel rounds, and matches a run on full state", async (ctx) => {
  const s = payroll(engine, contracts, { staff: 60 });
  const { accounts: _hidden, ...call } = s;
  const remote = new RemoteState(engine, mockRpc(s));
  const captured = await remote.capture(call);
  ctx.diagnostic(`${remote.requests} requests in ${remote.rounds} rounds`);
  assert.deepEqual(engine.run(captured), engine.run(s));
  assert.ok(remote.rounds <= 12 && remote.requests > 60);
});

test("negative control: answers from the failed run's state alone are wrong", async () => {
  const s = payroll(engine, contracts, { staff: 3, deadline: 5n });
  const { accounts: _hidden, ...call } = s;
  const captured = await new RemoteState(engine, mockRpc(s)).capture(call);
  const naive = explainFailure(engine, captured, engine.record(captured));
  assert.ok(naive?.flips.every((f) => f.effect === "advances"));
});
