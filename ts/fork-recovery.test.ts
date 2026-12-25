import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { ASYNC_OUTPUT, ASYNC_REQUEST, WasmMemoryBridge, type EvmWasmExports, type Hex } from "./abi.ts";
import { createEvm } from "./evm.ts";
import { createCachedStateProvider, createJsonRpcProvider, driveAsyncExecution, type StateProvider } from "./fork.ts";

const CALLER: Hex = `0x${"ca".repeat(20)}`;
const TARGET: Hex = `0x${"7a".repeat(20)}`;
const OTHER: Hex = `0x${"be".repeat(20)}`;
const EMPTY_CODE_HASH: Hex = "0xc5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470";

const word = (value: bigint): Hex => `0x${value.toString(16).padStart(64, "0")}`;
const words = (...values: ReadonlyArray<bigint>): Hex => `0x${values.map((v) => word(v).slice(2)).join("")}`;

interface RpcRequest { readonly id: number; readonly method: string; readonly params: ReadonlyArray<unknown>; }
type Failure = (request: RpcRequest) => Response | Promise<Response>;

const reply = (id: number, body: Record<string, unknown>, status = 200): Response =>
  new Response(JSON.stringify({ jsonrpc: "2.0", id, ...body }), { status });

/** What a node or its gateway sends instead of an answer. The 429 body carries a well-formed zero on purpose. */
const FAILURES: ReadonlyArray<{ readonly name: string; readonly respond: Failure; readonly message: RegExp }> = [
  { name: "HTTP 429", respond: ({ id }) => reply(id, { result: word(0n) }, 429), message: /429/ },
  {
    name: "JSON-RPC error",
    respond: ({ id }) => reply(id, { error: { code: -32000, message: "header not found" } }),
    message: /-32000: header not found/,
  },
  { name: "null result", respond: ({ id }) => reply(id, { result: null }), message: /returned/ },
  { name: "HTML gateway page", respond: () => new Response("<html>bad gateway</html>"), message: /./ },
  { name: "dropped connection", respond: () => Promise.reject(new TypeError("socket closed")), message: /socket closed/ },
];
const RATE_LIMITED = FAILURES[0]!.respond;

/** In-memory JSON-RPC node with fixed state. `failNext` breaks one matching request; later ones are answered. */
class FakeNode {
  readonly requests: string[] = [];
  private pending: { readonly key: string; readonly respond: Failure } | null = null;

  failNext(key: string, respond: Failure): void { this.pending = { key, respond }; }
  count(key: string): number { return this.requests.filter((seen) => seen === key).length; }

  readonly fetch = (async (_url: string, init?: RequestInit): Promise<Response> => {
    const request = JSON.parse(String(init?.body)) as RpcRequest;
    const { method, params } = request;
    const key = method === "eth_getStorageAt" ? `${method}:${BigInt(String(params[1]))}` : method;
    this.requests.push(key);
    if (this.pending?.key === key) {
      const { respond } = this.pending;
      this.pending = null;
      return respond(request);
    }
    return reply(request.id, { result: this.answer(method, params) });
  }) as unknown as typeof globalThis.fetch;

  private answer(method: string, params: ReadonlyArray<unknown>): unknown {
    const address = params[0];
    switch (method) {
      case "eth_getStorageAt": return word(({ 1: 42n, 5: 5n } as Record<string, bigint>)[String(BigInt(String(params[1])))] ?? 0n);
      case "eth_getBalance": return ({ [CALLER]: "0x3e8", [TARGET]: "0x32", [OTHER]: "0x4d2" } as Record<string, string>)[String(address)] ?? "0x0";
      case "eth_getCode": return "0x";
      case "eth_getTransactionCount": return address === OTHER ? "0x9" : "0x0";
      case "eth_getBlockByNumber": return { number: "0x10", timestamp: "0x64", gasLimit: "0x1c9c380", miner: OTHER, mixHash: word(7n) };
      default: throw new Error(`unexpected RPC method ${method}`);
    }
  }

  provider(): StateProvider { return createJsonRpcProvider("https://rpc.invalid", { fetch: this.fetch }); }
  /** State reads only, for callers that pin the block context themselves. */
  stateOnly(): StateProvider {
    const { getStorageAt, getBalance, getCode, getTransactionCount } = this.provider();
    return { getStorageAt, getBalance, getCode, getTransactionCount };
  }
}

describe("JSON-RPC failures reach the caller and are not cached", () => {
  const reads: ReadonlyArray<{ readonly key: string; readonly read: (p: StateProvider) => Promise<unknown>; readonly value: unknown }> = [
    { key: "eth_getStorageAt:1", read: (p) => p.getStorageAt(TARGET, word(1n), "0x10"), value: word(42n) },
    { key: "eth_getBalance", read: (p) => p.getBalance(CALLER, "0x10"), value: 1000n },
    { key: "eth_getCode", read: (p) => p.getCode(TARGET, "0x10"), value: new Uint8Array(0) },
    { key: "eth_getTransactionCount", read: (p) => p.getTransactionCount(OTHER, "0x10"), value: 9n },
  ];
  for (const { name, respond, message } of FAILURES) {
    test(name, async () => {
      for (const { key, read, value } of reads) {
        const node = new FakeNode();
        const provider = createCachedStateProvider(node.provider());
        node.failNext(key, respond);
        await expect(read(provider)).rejects.toThrow(message);
        expect(await read(provider)).toEqual(value);
        expect(await read(provider)).toEqual(value);
        expect(node.requests).toEqual([key, key]);
      }
    });
  }
});

test("a failed state read ends the drive loop without answering the EVM and frees the request buffer", async () => {
  const memory = new WebAssembly.Memory({ initial: 1 });
  const live = new Map<number, number>();
  let next = 1024;
  let continued = 0;
  const bridge = new WasmMemoryBridge({
    memory,
    evm_alloc(len: number) { const ptr = next; next += len + 16; live.set(ptr, len); return ptr; },
    evm_free(ptr: number, len: number) { expect(live.get(ptr)).toBe(len); live.delete(ptr); },
    evm_call_ffi(_h: number, ptr: number) {
      new Uint8Array(memory.buffer)[ptr + ASYNC_REQUEST.OUTPUT_TYPE_OFFSET] = ASYNC_OUTPUT.NEED_BALANCE;
      return 1;
    },
    evm_continue_ffi() { continued++; return 0; },
  } as unknown as EvmWasmExports);
  const node = new FakeNode();
  node.failNext("eth_getBalance", RATE_LIMITED);

  await expect(driveAsyncExecution(bridge, 1, node.provider())).rejects.toThrow(/eth_getBalance HTTP 429/);
  expect(node.requests).toEqual(["eth_getBalance"]);
  expect(continued).toBe(0);
  expect(live.size).toBe(0);
});

const wasmPath = resolve(process.env.GUILLOTINE_WASM_DIR ?? resolve(import.meta.dir, "../zig-out/bin"), "guillotine_mini.wasm");

describe.skipIf(!existsSync(wasmPath))("one GuillotineEvm keeps working after its RPC fails (real WASM)", () => {
  const forkEvm = (stateProvider: StateProvider) =>
    createEvm({ wasm: new Uint8Array(readFileSync(wasmPath)), hardfork: "osaka", stateProvider });

  // <push operand> <opcode> PUSH0 MSTORE PUSH1 32 PUSH0 RETURN
  const kinds: ReadonlyArray<{ readonly key: string; readonly bytecode: Hex; readonly output: Hex }> = [
    { key: "eth_getStorageAt:1", bytecode: "0x6001545f5260205ff3", output: word(42n) },
    { key: "eth_getBalance", bytecode: `0x73${OTHER.slice(2)}315f5260205ff3`, output: word(1234n) },
    { key: "eth_getCode", bytecode: `0x73${OTHER.slice(2)}3f5f5260205ff3`, output: EMPTY_CODE_HASH },
    { key: "eth_getTransactionCount", bytecode: `0x73${OTHER.slice(2)}3f5f5260205ff3`, output: EMPTY_CODE_HASH },
  ];
  for (const { key, bytecode, output } of kinds) {
    test(`retrying after a failed ${key} returns the node's value`, async () => {
      const node = new FakeNode();
      const evm = await forkEvm(node.stateOnly());
      try {
        node.failNext(key, RATE_LIMITED);
        await expect(evm.call({ to: TARGET, bytecode })).rejects.toThrow(/HTTP 429/);
        const retried = await evm.call({ to: TARGET, bytecode });
        expect(retried.success).toBe(true);
        expect(retried.outputHex).toBe(output);
        expect(node.count(key)).toBe(2);
      } finally {
        evm.dispose();
      }
    });
  }

  // Overridden balances live in the EVM, not the RPC cache, so only the rollback can restore them.
  for (const { source, caller, target } of [
    { source: "fetched", caller: 1000n, target: 50n },
    { source: "overridden", caller: 2000n, target: 60n },
  ]) test(`a call aborted after a transfer, SSTORE and LOG leaves no trace in later calls (${source} balances)`, async () => {
    const node = new FakeNode();
    const evm = await forkEvm(node.stateOnly());
    try {
      if (source === "overridden") {
        evm.setBalance(CALLER, caller);
        evm.setBalance(TARGET, target);
      }
      // SSTORE(5, 7); LOG0; return SLOAD(1)
      const write = { caller: CALLER, to: TARGET, value: 100n, bytecode: "0x60076005555f5fa06001545f5260205ff3" } as const;
      // return SLOAD(5) ++ BALANCE(CALLER) ++ SELFBALANCE
      const inspect = {
        caller: CALLER, to: TARGET, bytecode: `0x6005545f5273${CALLER.slice(2)}316020524760405260605ff3`,
      } as const;

      node.failNext("eth_getStorageAt:1", RATE_LIMITED);
      await expect(evm.call(write)).rejects.toThrow(/eth_getStorageAt HTTP 429/);
      const inspected = await evm.call(inspect);
      expect(inspected.success).toBe(true);
      expect(inspected.outputHex).toBe(words(5n, caller, target));
      expect(inspected.logs).toEqual([]);
      expect(inspected.storageChanges).toEqual([]);

      const retried = await evm.call(write);
      expect(retried.success).toBe(true);
      expect(retried.outputHex).toBe(word(42n));
      expect(retried.logs).toEqual([{ address: TARGET, topics: [], data: "0x" }]);
      expect(retried.storageChanges).toEqual([{ address: TARGET, slot: word(5n), value: word(7n) }]);
      const changes = JSON.parse(retried.stateChangesJson ?? "null") as { balances: ReadonlyArray<{ address: Hex; balance: Hex }> };
      expect(Object.fromEntries(changes.balances.map((b) => [b.address, BigInt(b.balance)]))).toEqual({ [CALLER]: caller - 100n, [TARGET]: target + 100n });

      // Reads that succeeded before the failure come from the cache; only the failed one is repeated.
      expect(node.count("eth_getStorageAt:5")).toBe(1);
      expect(node.count("eth_getStorageAt:1")).toBe(2);
    } finally {
      evm.dispose();
    }
  });

  test("a failed block header fetch rejects before execution and the retry runs in the fetched block", async () => {
    const node = new FakeNode();
    const evm = await forkEvm(node.provider());
    try {
      // return NUMBER ++ TIMESTAMP ++ SLOAD(1)
      const params = { to: TARGET, bytecode: "0x435f524260205260015460405260605ff3" } as const;
      node.failNext("eth_getBlockByNumber", RATE_LIMITED);
      await expect(evm.call(params)).rejects.toThrow(/eth_getBlockByNumber HTTP 429/);
      expect(node.requests).toEqual(["eth_getBlockByNumber"]);
      const retried = await evm.call(params);
      expect(retried.success).toBe(true);
      expect(retried.outputHex).toBe(words(16n, 100n, 42n));
    } finally {
      evm.dispose();
    }
  });
});
