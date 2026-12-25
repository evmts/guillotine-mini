/**
 * Forked calls whose latency follows data-dependency depth instead of read count.
 * The scout decides what to fetch; the unmodified guillotine-mini WASM decides the answer.
 */
import { createEvm } from "@tevm/guillotine-mini";
import { scout } from "./scout.mjs";
import { RpcClient, pinState } from "./rpc.mjs";

export { scout, KnownState } from "./scout.mjs";
export { RpcClient, PinnedState, pinState } from "./rpc.mjs";

const bytes = (v) => {
  if (v === undefined || v === null) return new Uint8Array(0);
  if (v instanceof Uint8Array) return v;
  return Uint8Array.from(v.replace(/^0x/, "").match(/../g) ?? [], (b) => parseInt(b, 16));
};
const DEFAULT_TARGET = "0x0000000000000000000000000000000000000200"; // same default as the SDK

function seed(evm, state) {
  for (const [a, v] of state.code) evm.setCode(`0x${a}`, v);
  for (const [a, v] of state.balance) evm.setBalance(`0x${a}`, v);
  for (const [a, v] of state.nonce) evm.setNonce(`0x${a}`, v);
  for (const [k, v] of state.storage) evm.setStorage(`0x${k.slice(0, 40)}`, `0x${k.slice(40)}`, v);
}

/**
 * createForkRunner({ wasm, rpcUrl, blockTag?, hardfork?, blockContext?, client?, scout?, scoutFn?, nodeHint?, maxRounds? })
 *   nodeHint: true also asks the node for eth_createAccessList. The answer is only a
 *   prefetch hint, so a refusal, an override it ignores or a newer block cannot change results.
 *   .run(params, method = "call", ...args)  method: call | trace | callTrace | createAccessList | flamegraphSvg
 * params take the SDK's CallOptions plus overrides: { [address]: { code?, balance?, nonce?, storage? } }.
 */
export function createForkRunner(options) {
  const { rpcUrl, blockTag = "latest", maxRounds = 12, scoutFn = scout, nodeHint = false, ...rest } = options;
  const client = options.client ?? new RpcClient(rpcUrl, options.rpc);
  let compiled;
  const module = () => (compiled ??= rest.wasm instanceof WebAssembly.Module ? Promise.resolve(rest.wasm) : WebAssembly.compile(rest.wasm));

  /** Sent alongside the block header. A slow hint can delay the first scout pass. */
  async function askNode(params, tag) {
    if (!nodeHint || !params.to || params.bytecode !== undefined) return [];
    const hex = (v) => `0x${BigInt(v).toString(16)}`;
    const tx = { from: params.caller, to: params.to, data: params.data, gas: hex(params.gas ?? 1_000_000), value: hex(params.value ?? 0) };
    const answer = await client.single("eth_createAccessList", [tx, tag]);
    const items = [{ kind: "code", address: params.to.slice(2).toLowerCase() }];
    for (const e of answer?.accessList ?? []) {
      const address = e.address.slice(2).toLowerCase();
      if (address !== items[0].address) items.push({ kind: "code", address });
      for (const k of e.storageKeys) items.push({ kind: "storage", address, slot: k.slice(2).toLowerCase() });
    }
    return items;
  }

  async function prefetch(state, params, stats, hint) {
    const ctx = rest.blockContext ?? {}, b = state.block;
    const env = {
      to: BigInt(params.to ?? DEFAULT_TARGET), caller: BigInt(params.caller ?? 0), origin: BigInt(params.origin ?? 0),
      value: BigInt(params.value ?? 0), data: bytes(params.data), bytecode: bytes(params.bytecode), gasPrice: BigInt(params.gasPrice ?? 0),
      block: {
        number: b.number, timestamp: b.timestamp, gasLimit: b.gasLimit, baseFee: b.baseFeePerGas, coinbase: BigInt(b.coinbase), prevRandao: BigInt(b.prevRandao),
        chainId: BigInt(ctx.chainId ?? 1), blobBaseFee: BigInt(ctx.blobBaseFee ?? 0),
      },
    };
    const asked = new Set();
    const isNew = (m) => {
      const k = m.kind + m.address + (m.slot ?? "");
      return !asked.has(k) && !state[m.kind].has(m.address + (m.slot ?? "")) && !!asked.add(k);
    };
    // A late hint must never start reads after the authoritative run begins.
    const items = await hint;
    const predicted = items.filter(isNew);
    if (predicted.length) {
      stats.hinted = predicted.length;
      try { await state.fetch(predicted); } catch (e) { stats.hintError = String(e); }
    }
    let reach = 0; // how deep earlier passes were still finding reads
    for (let round = 0; round < maxRounds; round++) {
      const t = performance.now();
      let plan;
      try { plan = scoutFn(state, env, { maxIdleSteps: Math.max(50_000, 4 * reach), ...options.scout }); } catch (e) { stats.scoutError = String(e); return; }
      stats.scoutMs += performance.now() - t;
      stats.steps += plan.steps;
      reach = Math.max(reach, plan.lastFind ?? 0);
      const fresh = plan.misses.filter(isNew);
      if (fresh.length === 0) return;
      stats.rounds++;
      if (fresh.length) await state.fetch(fresh);
    }
  }

  async function run(params, method = "call", ...args) {
    const stats = { rounds: 0, scoutMs: 0, steps: 0, fetched: 0, late: 0 };
    const tag = params.blockTag ?? blockTag;
    const hint = askNode(params, typeof tag === "bigint" ? `0x${tag.toString(16)}` : tag).catch(() => []);
    const [state, wasm] = await Promise.all([pinState(client, params.blockTag ?? blockTag), module()]);
    for (const [address, o] of Object.entries(params.overrides ?? {})) {
      const a = address.slice(2).toLowerCase();
      if (o.code !== undefined) state.code.set(a, bytes(o.code));
      if (o.balance !== undefined) state.balance.set(a, BigInt(o.balance));
      if (o.nonce !== undefined) state.nonce.set(a, BigInt(o.nonce));
      for (const [slot, v] of Object.entries(o.storage ?? {})) state.storage.set(a + BigInt(slot).toString(16).padStart(64, "0"), BigInt(v));
    }
    await prefetch(state, params, stats, hint);
    const { overrides: _, blockTag: __, ...call } = params;
    // A fresh handle per call: the WASM instance keeps injected state between calls.
    // Seeding matters beyond latency. When a nested call misses, the engine replays the whole
    // message and its tracers keep the abandoned attempts. With state seeded it runs once.
    // The provider stays attached, so an unpredicted read is still fetched, never read as zero.
    const evm = await createEvm({ wasm, hardfork: rest.hardfork, blockContext: rest.blockContext, precompiles: rest.precompiles, stateProvider: state.provider(), blockTag: state.tag, cacheRpc: false });
    try {
      seed(evm, state);
      const result = await evm[method](call, ...args);
      stats.fetched = state.fetched; stats.late = state.late;
      return { result, stats, block: state.block };
    } finally { evm.dispose(); }
  }
  return { run, client };
}
