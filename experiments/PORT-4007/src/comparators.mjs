/** The original and the two best improvements available without a new execution model. */
import { createEvm } from "@tevm/guillotine-mini";
import { pinState } from "./rpc.mjs";

/** A. Today: published SDK, its own provider and cache. */
export async function original({ wasm, rpcUrl, hardfork, blockTag }, params) {
  const evm = await createEvm({ wasm, rpcUrl, hardfork, blockTag });
  try { return await evm.call(params); } finally { evm.dispose(); }
}

/** B1. Current WASM engine rerun with missing state read as zero, batch-fetching the misses. */
export async function rerunWithZeros({ wasm, client, hardfork, maxRounds = 12 }, params) {
  const state = await pinState(client);
  for (let round = 0; round < maxRounds; round++) {
    const misses = [];
    const guess = (kind, zero, show = (v) => v) => async (a, s) => {
      const address = a.slice(2).toLowerCase(), slot = kind === "storage" ? s.slice(2).toLowerCase() : undefined;
      const have = state[kind].get(address + (slot ?? ""));
      if (have !== undefined) return show(have);
      misses.push({ kind, address, slot });
      return zero;
    };
    const evm = await createEvm({ wasm, hardfork, cacheRpc: false, blockTag: state.tag, stateProvider: {
      getStorageAt: guess("storage", `0x${"0".repeat(64)}`, (v) => `0x${v.toString(16).padStart(64, "0")}`),
      getBalance: guess("balance", 0n), getCode: guess("code", new Uint8Array(0)), getTransactionCount: guess("nonce", 0n),
      getBlockByNumber: async () => state.block,
    } });
    let result;
    try { result = await evm.call(params); } finally { evm.dispose(); }
    if (misses.length === 0) return result;
    await state.fetch(misses);
  }
  return finishOn(state, { wasm, hardfork }, params);
}

/** B2. Ask the node for eth_createAccessList, then batch-fetch what it names. */
export async function nodeAccessList({ wasm, client, hardfork }, params) {
  const state = await pinState(client);
  const hexGas = `0x${BigInt(params.gas).toString(16)}`;
  const { accessList } = await client.single("eth_createAccessList", [{ from: params.caller, to: params.to, data: params.data, gas: hexGas }, state.tag]);
  const items = [{ kind: "code", address: params.to.slice(2) }];
  for (const e of accessList) {
    const address = e.address.slice(2).toLowerCase();
    if (address !== items[0].address) items.push({ kind: "code", address });
    for (const k of e.storageKeys) items.push({ kind: "storage", address, slot: k.slice(2).toLowerCase() });
  }
  await state.fetch(items);
  return finishOn(state, { wasm, hardfork }, params);
}

async function finishOn(state, { wasm, hardfork }, params) {
  const evm = await createEvm({ wasm, hardfork, cacheRpc: false, blockTag: state.tag, stateProvider: state.provider() });
  try { return await evm.call(params); } finally { evm.dispose(); }
}
