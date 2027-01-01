import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { after, before, test } from "node:test";
import { createEvm } from "@tevm/guillotine-mini";
import { createForkRunner, KnownState, RpcClient, scout } from "../src/index.mjs";
import { alu } from "../src/scout.mjs";
import { original, rerunWithZeros, nodeAccessList } from "../src/comparators.mjs";
import { observable, startRpc } from "../src/harness.mjs";
import { buildWorld, USER } from "../src/workloads.mjs";

const wasm = await WebAssembly.compile(readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm"))));
const world = buildWorld();
let rpc, base;
before(async () => { rpc = await startRpc(); base = { wasm, rpcUrl: rpc.url, hardfork: "cancun" }; });
after(() => rpc.stop());
const run = (params, extra = {}, method) => createForkRunner({ ...base, ...extra }).run(params, method);

test("every strategy returns the original's exact observable result", async () => {
  for (const [name, params] of Object.entries(world.calls)) {
    await rpc.reset();
    const want = observable(await original(base, params));
    const client = () => new RpcClient(rpc.url);
    assert.equal(observable((await run(params)).result), want, `${name} scout`);
    assert.equal(observable((await run(params, { nodeHint: true })).result), want, `${name} scout+hint`);
    assert.equal(observable(await rerunWithZeros({ ...base, client: client() }, params)), want, `${name} rerun`);
    assert.equal(observable(await nodeAccessList({ ...base, client: client() }, params)), want, `${name} access list`);
  }
});

test("representative calls are fully predicted, in rounds bounded by dependency depth", async () => {
  const limit = { "proxy-transfer": 4, "wallet-40-tokens": 5, "swap-3-hops": 7, "lending-health": 6 };
  for (const name of world.representative) {
    await rpc.reset();
    const { stats } = await run(world.calls[name], { scout: { maxMs: 1e4 } });
    assert.equal(stats.late, 0, `${name}: reads the scout missed`);
    assert.ok(stats.rounds <= limit[name], `${name}: ${stats.rounds} rounds`);
  }
});

test("traces, call trees and flamegraphs match a run where all state was local", async () => {
  // Reference: the original engine with every account preloaded and no provider attached.
  const b = { chainId: 1n, blockNumber: 21_000_000n, timestamp: 1_800_000_100n, gasLimit: 0x2255100n, baseFee: 10n ** 9n, coinbase: `0x${"11".repeat(20)}`, prevRandao: `0x${"22".repeat(32)}` };
  const local = async () => {
    const evm = await createEvm({ wasm, hardfork: "cancun", blockContext: b });
    for (const [a, x] of Object.entries(world.accounts)) {
      evm.setCode(a, x.code); evm.setBalance(a, BigInt(x.balance)); evm.setNonce(a, x.nonce);
      for (const [k, v] of Object.entries(x.storage)) evm.setStorage(a, k, v);
    }
    return evm;
  };
  const view = { trace: (r) => r.rawJsonl, callTrace: (r) => JSON.stringify(r.callFrame), flamegraphSvg: (r) => r.folded };
  await rpc.reset();
  for (const name of ["proxy-transfer", "swap-3-hops", "lending-health", "revert-short"]) {
    for (const [method, get] of Object.entries(view)) {
      const evm = await local();
      const want = get(await evm[method](world.calls[name]));
      evm.dispose();
      assert.ok(want.length > 100);
      const { result, stats } = await run(world.calls[name], { scout: { maxMs: 1e4 } }, method);
      assert.equal(stats.late, 0);
      assert.ok(get(result) === want, `${name} ${method}`);
    }
  }
  // Baseline defect this removes: the original keeps every replayed attempt in the trace.
  const evm = await createEvm({ ...base });
  const forked = await evm.trace(world.calls["proxy-transfer"]);
  evm.dispose();
  const clean = await run(world.calls["proxy-transfer"], {}, "trace");
  assert.ok(forked.steps.length > 2 * clean.result.steps.length, `${forked.steps.length} vs ${clean.result.steps.length}`);
});

test("negative control: a useless, hostile or crashing scout cannot change the answer", async () => {
  const params = world.calls["swap-3-hops"];
  await rpc.reset();
  const want = observable(await original(base, params));
  const junk = { misses: Array.from({ length: 50 }, (_, i) => ({ kind: "storage", address: (i + 1).toString(16).padStart(40, "f"), slot: i.toString(16).padStart(64, "0") })), steps: 0 };
  const blind = await run(params, { scoutFn: () => ({ misses: [], steps: 0 }) });
  assert.equal(observable(blind.result), want);
  assert.ok(blind.stats.late > 50, "without a scout every read is late, as in the original");
  assert.equal(observable((await run(params, { scoutFn: () => junk })).result), want);
  const crashed = await run(params, { scoutFn: () => { throw new Error("boom"); } });
  assert.equal(observable(crashed.result), want);
  assert.match(crashed.stats.scoutError, /boom/);
});

test("negative control: the comparison notices one corrupted storage word", async () => {
  const params = world.calls["wallet-40-tokens"];
  await rpc.reset();
  const want = observable(await original(base, params));
  const client = new RpcClient(rpc.url);
  const many = client.many.bind(client);
  let hit = 0;
  client.many = async (reqs) => (await many(reqs)).map((r, i) => (reqs[i][0] === "eth_getStorageAt" && BigInt(r) === 7n * 10n ** 18n && ++hit === 1 ? `0x${(8n * 10n ** 18n).toString(16).padStart(64, "0")}` : r));
  const got = observable((await run(params, { client })).result);
  assert.equal(hit, 1);
  assert.notEqual(got, want);
});

test("scout arithmetic matches the original engine on edge and random words", async () => {
  const evm = await createEvm({ wasm, hardfork: "osaka" });
  const edge = [0n, 1n, 2n, 31n, 32n, 255n, 256n, (1n << 255n) - 1n, 1n << 255n, (1n << 256n) - 1n, (1n << 256n) - 2n];
  let seed = 7n;
  const next = () => { let v = 0n; for (let i = 0; i < 4; i++) { seed = (seed * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n); v = (v << 64n) | seed; } return v >> (seed >> 58n); };
  const sets = [];
  for (const a of edge) for (const b of edge) sets.push([a, b, edge[(sets.length * 5) % edge.length]]);
  for (let i = 0; i < 150; i++) sets.push([next(), next(), next()]);
  const w = (v) => v.toString(16).padStart(64, "0");
  let checked = 0;
  for (let op = 0x01; op <= 0x1e; op++) {
    if (op > 0x0b && op < 0x10) continue;
    const n = [0x15, 0x19, 0x1e].includes(op) ? 1 : op === 8 || op === 9 ? 3 : 2;
    for (const full of sets) {
      const args = full.slice(0, n);
      const code = `0x${args.slice().reverse().map((v) => `7f${w(v)}`).join("")}${op.toString(16).padStart(2, "0")}5f5260205ff3`;
      const r = evm.callSync({ bytecode: code, gas: 1_000_000n });
      assert.ok(r.success);
      assert.equal(alu(op, args.slice().reverse()), BigInt(r.outputHex), `op ${op.toString(16)} ${args}`);
      checked++;
    }
  }
  evm.dispose();
  assert.ok(checked > 6000);
});

test("unknown values never leak: a slot derived from a missing word is not requested", () => {
  const st = new KnownState();
  // SLOAD(SLOAD(0)); SLOAD(5)
  const env = { to: 0x200n, caller: 0n, origin: 0n, value: 0n, data: new Uint8Array(0), bytecode: Uint8Array.from([0x5f, 0x54, 0x54, 0x50, 0x60, 5, 0x54, 0]), gasPrice: 0n, block: {} };
  assert.deepEqual(scout(st, env).misses.map((m) => Number(`0x${m.slot}`)), [0, 5]);
  st.storage.set("0".repeat(37) + "200" + "0".repeat(64), 9n);
  assert.deepEqual(scout(st, env).misses.map((m) => Number(`0x${m.slot}`)), [9, 5]);
});

test("adversarial bytecode stays inside the budget", () => {
  const st = new KnownState();
  // JUMPDEST GAS PUSH0 JUMPI PUSH0 JUMP: loops forever, forking on an unknown word each time.
  const bytecode = Uint8Array.from([0x5b, 0x5a, 0x5f, 0x57, 0x5f, 0x56]);
  const env = { to: 0x200n, caller: 0n, origin: 0n, value: 0n, data: new Uint8Array(0), bytecode, gasPrice: 0n, block: {} };
  const t = performance.now();
  const plan = scout(st, env);
  assert.ok(plan.truncated);
  assert.ok(performance.now() - t < 1000);
});

test("hypothetical code: overridden implementation runs, and a node's stale hint is harmless", async () => {
  // Replace the proxied token logic with: balanceOf-like stub returning slot 0x2a of the proxy.
  const stub = "0x602a545f5260205ff3";
  const params = { ...world.calls["proxy-transfer"], overrides: { [world.tokenImpl]: { code: stub }, [world.calls["proxy-transfer"].to]: { storage: { "0x2a": 77n } } } };
  await rpc.reset();
  for (const nodeHint of [false, true]) {
    const { result, stats } = await run(params, { nodeHint });
    assert.equal(BigInt(result.outputHex), 77n);
    assert.equal(stats.late, 0);
  }
});

test("moving chain: pinned reads never mix blocks", async () => {
  const cfg = { rtt: 10, blockEveryMs: 60 };
  await rpc.reset(cfg);
  const pinned = (await run(world.gapCall)).result;
  await rpc.reset();
  const still = (await original(base, world.gapCall)).outputHex;
  assert.equal(pinned.outputHex, still);
  await rpc.reset(cfg);
  const torn = (await original(base, world.gapCall)).outputHex;
  assert.notEqual(torn, still, "the original reads \"latest\" per slot, so it mixes blocks");
  // The fix does not need the scout: pinning the tag is enough on the current stack.
  await rpc.reset(cfg);
  assert.equal((await original({ ...base, blockTag: 21_000_000n }, world.gapCall)).outputHex, still);
});

test("hostile endpoints: no batching, tiny batches, failing items, no access lists", async () => {
  const params = world.calls["swap-3-hops"];
  await rpc.reset();
  const want = observable(await original(base, params));
  await rpc.reset({ batch: false });
  assert.equal(observable((await run(params)).result), want);
  await rpc.reset({ maxBatch: 5 });
  assert.equal(observable((await run(params)).result), want);
  await rpc.reset({ accessList: false });
  assert.equal(observable((await run(params, { nodeHint: true })).result), want);
  await rpc.reset({ failEvery: 20 });
  await assert.rejects(original(base, params), /rate limited/);
  await rpc.reset({ failEvery: 20 });
  assert.equal(observable((await run(params)).result), want, "failed prefetch items are retried once by the real run");
  // A read that keeps failing must surface as an error, never as zero.
  await rpc.reset({ failEvery: 1 });
  await assert.rejects(run({ ...params, to: USER }));
});
