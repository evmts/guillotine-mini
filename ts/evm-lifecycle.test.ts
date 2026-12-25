import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { hexToBytes, type Hex } from "./abi.ts";
import { createEvm, type CreateEvmOptions, type GuillotineEvm } from "./evm.ts";
import type { StateProvider } from "./fork.ts";

const dir = [process.env.GUILLOTINE_WASM_DIR, resolve(import.meta.dir, "../zig-out/bin")]
  .find((path) => path && existsSync(resolve(path, "guillotine_mini.wasm")));
const wasm = dir ? new Uint8Array(readFileSync(resolve(dir, "guillotine_mini.wasm"))) : null;

const word = (value: bigint | number): Hex => `0x${BigInt(value).toString(16).padStart(64, "0")}`;
const sleep = (ms: number): Promise<void> => new Promise((done) => setTimeout(done, ms));
const TARGET: Hex = "0x0000000000000000000000000000000000000200";
const CALLEE: Hex = "0x0000000000000000000000000000000000000202";
const RETURN_SLOT_0: Hex = "0x5f545f5260205ff3";
const RETURN_SLOT_1: Hex = "0x6001545f5260205ff3";

const provider = (overrides: Partial<StateProvider> = {}): StateProvider => ({
  getStorageAt: async (_address, slot) => word(BigInt(slot) + 100n),
  getBalance: async () => 0n,
  getCode: async () => new Uint8Array(0),
  getTransactionCount: async () => 0n,
  ...overrides,
});
const open = (options: Partial<CreateEvmOptions> = {}): Promise<GuillotineEvm> => createEvm({ wasm: wasm!, ...options });

describe.skipIf(!wasm)("GuillotineEvm lifecycle on the real WASM engine", () => {
  test("overlapping fork calls each return their own result", async () => {
    let reads = 0;
    using evm = await open({
      stateProvider: provider({
        getStorageAt: async (_address, slot) => {
          await sleep(reads++ === 0 ? 2 : 10);
          return word(BigInt(slot) + 100n);
        },
      }),
    });
    const [a, b] = await Promise.all([evm.call({ bytecode: RETURN_SLOT_0 }), evm.call({ bytecode: RETURN_SLOT_1 })]);
    expect(a.outputHex).toBe(word(100));
    expect(b.outputHex).toBe(word(101));
  });

  test("overlapping traces each return their own steps", async () => {
    using evm = await open();
    const [a, b] = await Promise.all([evm.trace({ bytecode: "0x6001600200" }), evm.trace({ bytecode: "0x00" })]);
    expect(a.steps.map((step) => step.opName)).toEqual(["PUSH1", "PUSH1", "STOP"]);
    expect(b.steps.map((step) => step.opName)).toEqual(["STOP"]);
  });

  test("a failed state read fails one call and leaves the instance usable", async () => {
    let reads = 0;
    using evm = await open({
      stateProvider: provider({
        getStorageAt: async () => {
          if (reads++ === 0) throw new Error("upstream unavailable");
          return word(42);
        },
        getBlockByNumber: async () => ({
          number: 5n, timestamp: 6n, gasLimit: 30_000_000n, baseFeePerGas: 0n, coinbase: TARGET, prevRandao: word(1),
        }),
      }),
    });
    await expect(evm.call({ bytecode: RETURN_SLOT_0, gasPrice: 7n })).rejects.toThrow("upstream unavailable");
    const retry = await evm.call({ bytecode: RETURN_SLOT_0, gasPrice: 7n });
    expect(retry.success).toBe(true);
    expect(retry.outputHex).toBe(word(42));
    expect(reads).toBe(2);
  });

  test("fork-mode observers record one attempt, as if the state were local", async () => {
    // CALL(0xffff, CALLEE); STOP. The callee runs SLOAD(1); LOG0(0, 0); STOP.
    const params = { bytecode: "0x5f5f5f5f5f61020261fffff15000", gas: 1_000_000 } as const;
    const callee: Hex = "0x600154505f5fa000";
    using fork = await open({
      stateProvider: provider({ getCode: async (address) => hexToBytes(address === CALLEE ? callee : "0x") }),
    });
    using local = await open();
    local.setCode(CALLEE, callee);
    local.setStorage(CALLEE, 1n, 101n);

    const [forked, expected] = [await fork.trace(params), await local.trace(params)];
    expect(expected.steps.map((step) => step.opName)).toContain("LOG0");
    expect(forked.steps).toEqual(expected.steps);
    const frames = [await fork.callTrace(params, { withLog: true }), await local.callTrace(params, { withLog: true })];
    expect(frames[1]?.callFrame?.calls).toHaveLength(1);
    expect(frames[0]?.callFrame).toEqual(frames[1]?.callFrame);
    expect((await fork.flamegraphSvg(params)).folded).toBe((await local.flamegraphSvg(params)).folded);
  });

  test("sync mutations cannot replace an execution waiting for its provider", async () => {
    using evm = await open({ stateProvider: provider() });
    const waiting = evm.call({ bytecode: RETURN_SLOT_0 });
    expect(() => evm.callSync({ bytecode: "0x00" })).toThrow(/busy/);
    expect(() => evm.setGasPrice(10n)).toThrow(/busy/);
    expect(() => evm.setBlockContext({ timestamp: 10n })).toThrow(/busy/);
    expect(() => evm.setStorage(TARGET, 0, 1)).toThrow(/busy/);
    expect((await waiting).outputHex).toBe(word(100));
    evm.setGasPrice(10n);
  });

  test("dispose waits for a call suspended on its provider", async () => {
    let answer: (value: Hex) => void = () => {};
    const evm = await open({ stateProvider: provider({ getStorageAt: () => new Promise<Hex>((done) => { answer = done; }) }) });
    const destroyed: string[] = [];
    const { evm_destroy: destroy, evm_continue_ffi: resume } = evm.bridge.exports;
    (evm.bridge as { exports: object }).exports = {
      ...evm.bridge.exports,
      evm_destroy: (handle: number) => { destroyed.push("destroy"); destroy(handle); },
      evm_continue_ffi: (...args: Parameters<typeof resume>) => { destroyed.push("resume"); return resume(...args); },
    };
    const pending = evm.call({ bytecode: RETURN_SLOT_0 });
    await sleep(1);
    evm.dispose();
    answer(word(1));
    await expect(pending).rejects.toThrow(/disposed/);
    await sleep(0);
    expect(destroyed.at(-1)).toBe("destroy");
    expect(destroyed.filter((entry) => entry === "destroy")).toHaveLength(1);
    expect(() => evm.callSync({ bytecode: "0x00" })).toThrow(/disposed/);
  });

  test("call options apply to one call and setters persist", async () => {
    using evm = await open();
    const sload: Hex = "0x60015400";
    const accessList = [{ address: TARGET, storageKeys: [word(1)] }];
    const gas = (options = {}): bigint => evm.callSync({ bytecode: sload, ...options }).gasUsed;
    expect([gas(), gas({ accessList }), gas()]).toEqual([2103n, 103n, 2103n]);
    evm.setAccessList(accessList);
    expect([gas(), gas({ accessList: [] }), gas()]).toEqual([103n, 2103n, 103n]);

    // MSTORE(0, ORIGIN); MSTORE(32, GASPRICE); RETURN(0, 64)
    const environment = (options = {}): bigint[] => {
      const { outputHex } = evm.callSync({ bytecode: "0x325f523a60205260405ff3", caller: CALLEE, ...options });
      return [BigInt(outputHex.slice(0, 66)), BigInt(`0x${outputHex.slice(66)}`)];
    };
    expect(environment({ origin: "0x99", gasPrice: 9n })).toEqual([0x99n, 9n]);
    expect(environment()).toEqual([0x202n, 0n]);
    expect(environment({ caller: TARGET })).toEqual([0x200n, 0n]);
    evm.setOrigin("0x77");
    evm.setGasPrice(5n);
    expect(environment({ origin: "0x99", gasPrice: 9n })).toEqual([0x99n, 9n]);
    expect(environment()).toEqual([0x77n, 5n]);

    // MSTORE(0, BLOBHASH(0)); RETURN(0, 32)
    const blob = (options = {}): Hex => evm.callSync({ bytecode: "0x5f495f5260205ff3", ...options }).outputHex;
    expect([blob({ blobHashes: [word(3)] }), blob()]).toEqual([word(3), word(0)]);
  });

  test("a rejected block context does not poison later ones", async () => {
    using evm = await open();
    expect(() => evm.setBlockContext({ coinbase: `0x${"11".repeat(21)}` })).toThrow(/20 bytes/);
    evm.setBlockContext({ blockNumber: 9n });
    expect(evm.callSync({ bytecode: "0x435f5260205ff3" }).outputHex).toBe(word(9));
  });

  test("decodeRevert describes the last execution in the declared shape", async () => {
    using evm = await open();
    evm.callSync({ bytecode: "0x365f5f37365ffd", data: `0x4e487b71${word(0x11).slice(2)}` });
    expect(evm.decodeRevert()).toMatchObject({ kind: "panic", selector: "0x4e487b71", panicCode: 0x11 });
    evm.callSync({ bytecode: "0xfe" });
    expect(evm.decodeRevert()).toMatchObject({ kind: "halt", error: "invalid opcode", raw: "0x" });
    evm.callSync({ bytecode: "0x602a5f5260205ff3" });
    expect(evm.decodeRevert()).toBeNull();
  });
});

test("hexToBytes rejects every non-hex character", () => {
  for (const bad of ["0x1g", "0xg1", "0x-1", "0x 1", "0x1 ", "0x12zz34", "0x0x12"]) {
    expect(() => hexToBytes(bad)).toThrow(/Invalid hex/);
  }
  expect(hexToBytes("0xAbC")).toEqual(new Uint8Array([0x0a, 0xbc]));
  expect(hexToBytes("0x")).toEqual(new Uint8Array(0));
});
