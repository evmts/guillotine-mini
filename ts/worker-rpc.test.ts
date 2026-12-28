import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { handleEvmWorkerRequest, type WorkerDispatchOverrides } from "../cloudflare/evm-worker.ts";
import { hexToBytes, type Hex } from "./abi.ts";
import { createEvm } from "./evm.ts";
import type { StateProvider } from "./fork.ts";

const dir = [process.env.GUILLOTINE_WASM_DIR, resolve(import.meta.dir, "../zig-out/bin")]
  .find((path) => path && existsSync(resolve(path, "guillotine_mini.wasm")));
const wasm = dir ? new Uint8Array(readFileSync(resolve(dir, "guillotine_mini.wasm"))) : new Uint8Array();

const TARGET: Hex = "0x0000000000000000000000000000000000000200";
const CALLEE: Hex = "0x0000000000000000000000000000000000000202";
const word = (value: number): Hex => `0x${value.toString(16).padStart(64, "0")}`;

interface RpcAnswer { readonly id: number | null; readonly result?: Hex; readonly error?: { readonly code: number; readonly message: string } }
async function rpc<T = RpcAnswer>(body: unknown, overrides: WorkerDispatchOverrides = { wasm, precompiles: [] }, env = {}): Promise<T> {
  const request = new Request("https://edge.mini.tevm.sh/", { method: "POST", body: JSON.stringify(body) });
  const response = await handleEvmWorkerRequest(request, env, overrides);
  expect(response.status).toBe(200);
  return (await response.json()) as T;
}

describe("edge worker JSON-RPC envelope", () => {
  test("malformed requests get an Invalid Request answer", async () => {
    for (const body of [null, 1, "eth_call", {}, [], { id: 3, method: 7 }]) {
      const answer = await rpc(body);
      expect(answer.error?.code).toBe(-32600);
      expect(answer.id).toBe((body as { id?: number } | null)?.id ?? null);
    }
  });

  test("a malformed or failing batch entry does not fail the others", async () => {
    const answers = await rpc<RpcAnswer[]>(
      [null, { id: 1, method: "eth_chainId" }, { id: 2, method: "eth_call", params: [{ to: TARGET }] }],
      { wasm: new Uint8Array([0, 1, 2]), precompiles: [] },
    );
    expect(answers.map((answer) => answer.id)).toEqual([null, 1, 2]);
    expect(answers[0]?.error?.code).toBe(-32600);
    expect(answers[1]?.result).toBe("0x1");
    expect(answers[2]?.error?.code).toBe(-32000);
  });
});

describe.skipIf(!dir)("edge worker execution on the real WASM engine", () => {
  const estimate = async (call: object, stateProvider?: StateProvider, env = {}): Promise<bigint> => {
    const answer = await rpc({ id: 1, method: "eth_estimateGas", params: [call] }, { wasm, precompiles: [], stateProvider }, env);
    expect(answer.error).toBeUndefined();
    return BigInt(answer.result!);
  };

  test("an unknown fork is an error answer, not an exception", async () => {
    const answer = await rpc({ id: 1, method: "eth_call", params: [{ to: TARGET }] }, undefined, { HARDFORK: "nope" });
    expect(answer.error?.message).toContain("nope");
  });

  test("the gas estimate is enough to run through a proxy", async () => {
    // Loop 8,000 times (about 200k gas) behind a proxy that forwards all gas and reverts on failure.
    const burner = hexToBytes("0x611f405b600190038060035700");
    const proxy = hexToBytes("0x5f5f5f5f6102025af4600f575f5ffd5b00");
    let reads = 0;
    const stateProvider: StateProvider = {
      getStorageAt: async () => word(0),
      getBalance: async () => 0n,
      getCode: async (address) => { reads++; return address === CALLEE ? burner : address === TARGET ? proxy : new Uint8Array(0); },
      getTransactionCount: async () => 1n,
    };
    const gas = await estimate({ to: TARGET }, stateProvider);
    expect(reads).toBe(2); // the probes reuse the request's cache
    const run = async (limit: bigint): Promise<{ success: boolean; gasUsed: bigint }> => {
      using evm = await createEvm({ wasm, stateProvider });
      return await evm.call({ to: TARGET, gas: limit });
    };
    expect((await run(gas - 21_000n)).success).toBe(true);
    const { gasUsed } = await run(1_000_000n);
    expect(gas - 21_000n).toBeLessThan((gasUsed * 105n) / 100n);
  });

  test("the gas estimate covers the calldata floor and the access list", async () => {
    expect(await estimate({ to: TARGET })).toBe(21_000n);
    // 1,000 nonzero bytes: 37,000 intrinsic, 61,000 under EIP-7623.
    expect(await estimate({ to: TARGET, data: `0x${"ff".repeat(1000)}` })).toBe(61_000n);
    expect(await estimate({ to: TARGET, accessList: [{ address: CALLEE, storageKeys: [word(1), word(2)] }] })).toBe(27_200n);
    // A listed slot is warm: PUSH1 (3) + SLOAD (100) instead of 2,100.
    const accessList = [{ address: TARGET, storageKeys: [word(1)] }];
    expect(await estimate({ bytecode: "0x60015400" })).toBe(23_103n);
    expect(await estimate({ bytecode: "0x60015400", accessList })).toBe(21_000n + 2_400n + 1_900n + 103n);
  });

  test("Amsterdam estimates use its base charge, floor, access list and state gas", async () => {
    const amsterdam = (call: object): Promise<bigint> => estimate(call, undefined, { HARDFORK: "amsterdam" });
    expect(await amsterdam({ to: TARGET })).toBe(15_000n);
    expect(await amsterdam({ from: TARGET, to: TARGET })).toBe(12_000n);
    // 64 per byte, zero or not: 12,000 + 3,000 + 64,000.
    expect(await amsterdam({ to: TARGET, data: `0x${"00".repeat(1000)}` })).toBe(79_000n);
    // One address and two keys: 2,900 + 4,000, plus 64 * 84 for the list data.
    const accessList = [{ address: CALLEE, storageKeys: [word(1), word(2)] }];
    expect(await amsterdam({ to: TARGET, accessList })).toBe(15_000n + 6_900n + 5_376n);
    // PUSH1, PUSH1, SSTORE to a cold new slot: 12,100 regular and 64 * 1,530 state gas.
    expect(await amsterdam({ bytecode: "0x6001600055" })).toBe(15_000n + 6n + 12_100n + 97_920n);
  });

  test("access list gas matches replay with the returned list", async () => {
    const call = { to: TARGET, bytecode: "0x60015400" };
    const { result } = await rpc<{ result: { accessList: unknown[]; gasUsed: Hex } }>({
      id: 1, method: "eth_createAccessList", params: [call],
    });
    expect(result.accessList.length).toBeGreaterThan(0);
    expect(BigInt(result.gasUsed)).toBe(await estimate({ ...call, accessList: result.accessList }));
  });

  test("contract creation and unknown tracers are refused instead of answered wrongly", async () => {
    for (const method of ["eth_call", "eth_estimateGas", "eth_createAccessList", "debug_traceCall"]) {
      for (const call of [{}, { data: "0x" }, { input: "0x" }, { data: "0x6001600c60003960016000f300" }]) {
        const answer = await rpc({ id: 1, method, params: [call] });
        expect(answer.error?.code).toBe(-32602);
      }
    }
    const params = [{ bytecode: "0x00" }, "latest", { tracer: "prestateTracer" }];
    const traced = await rpc({ id: 1, method: "debug_traceCall", params });
    expect(traced.error).toEqual({ code: -32602, message: "Unsupported tracer: prestateTracer" });
  });
});
