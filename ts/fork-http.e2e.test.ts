import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { resolve } from "node:path";
import type { Hex } from "./abi.ts";
import { createEvm, type CreateEvmOptions } from "./evm.ts";
import { createCachedStateProvider, createJsonRpcProvider } from "./fork.ts";

// createEvm({ rpcUrl }) -> fetch -> loopback HTTP node -> real WASM -> decoded result.
const path = resolve(process.env.GUILLOTINE_WASM_DIR || resolve(import.meta.dir, "../zig-out/bin"), "guillotine_mini.wasm");
const open = (options: Partial<CreateEvmOptions>) =>
  createEvm({ wasm: new Uint8Array(readFileSync(path)), blockTag: BEFORE, ...options });
const word = (value: bigint | number | Hex): Hex => `0x${BigInt(value).toString(16).padStart(64, "0")}`;

const TOKEN: Hex = "0x70ce000000000000000000000000000000000001";
const VAULT: Hex = "0xa017000000000000000000000000000000000002";
const BOB: Hex = "0xb0b0000000000000000000000000000000000004";
const TRANSFER: Hex = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
const CODE: Record<string, Hex> = {
  // call(sload(0), calldata), then return or bubble the revert
  [VAULT]: "0x365f5f375f5f365f5f5f545af13d5f5f3e6017573d5ffd5b3d5ff3",
  // balances[a] is slot uint160(a); slot 0 records the block of the last transfer
  [TOKEN]: `0x${[
    "5f3560e01c806370a0823114601b57", // balanceOf(address) -> 0x1b
    "63a9059cbb146026575f5ffd", // transfer(address,uint256) -> 0x26
    "5b600435545f5260205ff3", // 0x1b: return balances[arg0]
    "5b3354602435818111607757", // 0x26: amount > balances[caller] -> 0x77
    "808203335580600435805482019055435f55", // move the balance, slot 0 = block.number
    `5f52600435337f${TRANSFER.slice(2)}60205fa360015f5260205ff3`, // emit Transfer, return true
    "5b634e487b7160e01b5f52601160045260245ffd", // 0x77: revert Panic(0x11)
  ].join("")}`,
};
const BEFORE = 21_000_000n;
const AFTER = BEFORE + 1n;
const tag = (block: bigint): Hex => `0x${block.toString(16)}`;
const state = (vault: number, bob: number): Record<string, Record<string, Hex>> => ({
  [VAULT]: { [word(0)]: word(TOKEN) },
  [TOKEN]: { [word(VAULT)]: word(vault), [word(BOB)]: word(bob), [word(0)]: word(7) },
});
const CHAIN: Record<string, ReturnType<typeof state>> = { [tag(BEFORE)]: state(1000, 5), [tag(AFTER)]: state(700, 305) };

const servers: Server[] = [];
afterEach(() => { for (const server of servers.splice(0)) { server.close(); server.closeAllConnections(); } });

/** Knows only the two pinned blocks, and records every request that reaches the socket. */
async function startNode() {
  const wire: string[][] = [];
  let fault = { at: 0, kind: "" };
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const { id, method, params } = JSON.parse(body) as { id: number; method: string; params: [Hex, ...Hex[]] };
    wire.push([method, ...params]);
    const kind = fault.at === wire.length ? fault.kind : "";
    if (kind === "http-503") return void res.writeHead(503).end();
    if (kind === "truncated-body") {
      res.writeHead(200, { "content-length": "500" });
      return void res.write('{"jsonrpc":', () => res.destroy());
    }
    const [address, slot] = params;
    const storage = CHAIN[method === "eth_getBlockByNumber" ? address : params.at(-1)!];
    const replies: Record<string, unknown> = {
      eth_getBlockByNumber: { number: address, timestamp: "0x66800000", gasLimit: "0x1c9c380", baseFeePerGas: "0x7", miner: BOB, mixHash: word(9) },
      eth_getCode: CODE[address] ?? "0x",
      eth_getStorageAt: storage?.[address]?.[slot!] ?? word(0),
      eth_getBalance: "0x0",
      eth_getTransactionCount: "0x1",
    };
    const result = replies[method];
    const failed = kind === "rpc-error" || !storage || !result;
    res.end(JSON.stringify({ jsonrpc: "2.0", id, ...(failed ? { error: { code: -32000, message: "state pruned" } } : { result }) }));
  });
  servers.push(server);
  await new Promise<void>((ready) => server.listen(0, "127.0.0.1", ready));
  return {
    url: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
    drain: () => wire.splice(0),
    fail: (at: number, kind: string) => { fault = { at, kind }; },
  };
}

const pay = (amount: number) => ({ to: VAULT, data: `0xa9059cbb${word(BOB).slice(2)}${word(amount).slice(2)}` as Hex });
const writes = (json?: string | null) => Object.fromEntries((JSON.parse(json!).storage as Array<Record<string, Hex>>)
  .map((w) => [`${w.address}:${word(w.slot!)}`, [BigInt(w.originalValue!), BigInt(w.newValue!)]]));

describe.skipIf(!existsSync(path))("forked contract calls over a JSON-RPC socket", () => {
  test("a vault payment matches the same state held locally", async () => {
    const node = await startNode();
    using fork = await open({ rpcUrl: node.url });
    const { stateChangesJson, ...forked } = await fork.call(pay(300));
    using local = await open({
      blockContext: { blockNumber: BEFORE, timestamp: 0x66800000, gasLimit: 30_000_000, baseFee: 7, coinbase: BOB, prevRandao: 9 },
    });
    for (const [address, slots] of Object.entries(state(1000, 5))) {
      local.setCode(address as Hex, CODE[address]!);
      for (const [slot, value] of Object.entries(slots)) local.setStorage(address as Hex, slot as Hex, value);
    }
    expect(forked).toEqual(local.callSync(pay(300)));
    expect(forked).toMatchObject({
      success: true, outputHex: word(1), logs: [{ address: TOKEN, topics: [TRANSFER, word(VAULT), word(BOB)], data: word(300) }],
    });
    expect(writes(stateChangesJson)).toEqual({
      [`${TOKEN}:${word(VAULT)}`]: [1000n, 700n], [`${TOKEN}:${word(BOB)}`]: [5n, 305n], [`${TOKEN}:${word(0)}`]: [7n, BEFORE],
    });
    // One header, two codes and four slots; repeating the simulation is served from cache.
    expect(new Set(node.drain().map(String)).size).toBe(7);
    expect(await fork.call(pay(300))).toEqual({ ...forked, stateChangesJson });
    expect(node.drain()).toEqual([]);
  });

  test("one EVM moves between pinned blocks without mixing their state", async () => {
    const node = await startNode();
    using evm = await open({ rpcUrl: node.url });
    const covered = await evm.call(pay(800));
    expect(covered.success).toBe(true);
    const overdrawn = await evm.call({ ...pay(800), blockTag: AFTER });
    expect(overdrawn).toMatchObject({ success: false, logs: [], storageChanges: [] });
    expect(evm.decodeRevert(overdrawn.output)).toMatchObject({ kind: "panic", panicCode: 0x11 });
    const emptied = await evm.call({ ...pay(700), blockTag: AFTER });
    expect(writes(emptied.stateChangesJson)).toMatchObject({ [`${TOKEN}:${word(VAULT)}`]: [700n, 0n], [`${TOKEN}:${word(0)}`]: [7n, AFTER] });
    expect(await evm.call(pay(800))).toEqual(covered);
  });

  test.each([
    ["http-503", /HTTP 503/], ["rpc-error", /-32000: state pruned/], ["truncated-body", /./],
  ])("%s on any request rejects, and a new EVM resumes from the shared cache", async (kind, message) => {
    const node = await startNode();
    using healthy = await open({ rpcUrl: node.url });
    const expected = await healthy.call(pay(300));
    const requests = node.drain();
    expect(requests).toHaveLength(7);
    for (let at = 1; at <= requests.length; at++) {
      const shared = { stateProvider: createCachedStateProvider(createJsonRpcProvider(node.url)), cacheRpc: false };
      node.fail(at, kind);
      const interrupted = await open(shared);
      await expect(interrupted.call(pay(300))).rejects.toThrow(message);
      interrupted.dispose();
      expect(node.drain()).toEqual(requests.slice(0, at));
      node.fail(0, "");
      using replacement = await open(shared);
      expect(await replacement.call(pay(300))).toEqual(expected);
      expect(node.drain()).toEqual(requests.slice(at - 1)); // only unread state is fetched
    }
  }, 20_000);
});
