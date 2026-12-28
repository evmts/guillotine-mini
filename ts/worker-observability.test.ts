import { describe, expect, spyOn, test } from "bun:test";
import worker, { type EvmWorkerEnv } from "../cloudflare/evm-worker.ts";
import * as sdk from "./index.ts";

const module = new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]));
const zero = { ok: 0, invalid: 0, setup: 0, internal: 0, reverted: 0, failedTrace: 0 };
const request = (path: string, init?: RequestInit) => new Request(`https://edge.invalid${path}?private-query`, init);
const rpc = (body: unknown) => request("/private-path", {
  method: "POST",
  headers: { authorization: "private-header", "x-rpc-url": "https://private.invalid/rpc" },
  body: JSON.stringify(body),
});

function event(route: string, status: number, outcome: string, counts: Partial<typeof zero> = {}, batch = false) {
  return {
    event: "evm.request", route, status, outcome, batch,
    counts: { ...zero, ...counts },
    durationMs: expect.any(Number),
  };
}

async function dispatch(req: Request, expected: ReturnType<typeof event>, env: EvmWorkerEnv = {}) {
  using log = spyOn(console, "log").mockImplementation(() => {});
  const response = await worker.fetch(req, env);
  expect(response.status).toBe(expected.status);
  expect(response.headers.get("access-control-allow-origin")).toBe("*");
  // Exact argument and field sets catch accidental inclusion of request, response or exception data.
  expect(log.mock.calls).toEqual([[expected]]);
  expect(log.mock.calls[0]![0].durationMs).toBeGreaterThanOrEqual(0);
  return response;
}

describe("edge worker observability", () => {
  test("liveness stays independent of WASM and readiness checks configuration without I/O", async () => {
    using upstream = spyOn(globalThis, "fetch").mockRejectedValue(new Error("unexpected fetch"));
    for (const path of ["/", "/health"]) {
      const health = await dispatch(request(path), event("health", 200, "ok"));
      expect(await health.json()).toEqual({
        status: "ok", runtime: `guillotine-mini/${sdk.SDK_VERSION}`, hardfork: "osaka",
        methods: [
          "eth_call", "eth_estimateGas", "eth_createAccessList", "debug_traceCall", "eth_chainId", "web3_clientVersion",
        ],
      });
    }
    for (const env of [{}, { WASM_URL: "" }, { WASM_URL: "  " }]) {
      const res = await dispatch(request("/readyz"), event("ready", 503, "not_ready"), env);
      expect(await res.json()).toEqual({ status: "not_ready", wasmConfigured: false });
    }
    for (const env of [{ EVM_WASM: module }, { WASM_URL: "https://private.invalid/module" }]) {
      const res = await dispatch(request("/readyz"), event("ready", 200, "ok"), env);
      expect(await res.json()).toEqual({ status: "ready", wasmConfigured: true });
    }
    expect(upstream).not.toHaveBeenCalled();
  });

  test("preflight and HTTP errors have no RPC entries", async () => {
    await dispatch(request("/", { method: "OPTIONS" }), event("preflight", 204, "ok"));
    const method = await dispatch(request("/private"), event("unsupported", 405, "client_error"));
    expect(await method.json()).toMatchObject({ error: { code: -32600 } });
    const bad = request("/", { method: "POST", body: "{private" });
    const parse = await dispatch(bad, event("rpc", 400, "client_error"));
    expect(await parse.json()).toMatchObject({ error: { code: -32700 } });
  });

  test("single, empty batch and missing configuration preserve the original JSON-RPC envelopes", async () => {
    const chain = await dispatch(rpc({ method: "eth_chainId", id: 1 }), event("rpc", 200, "ok", { ok: 1 }));
    expect(await chain.json()).toEqual({ jsonrpc: "2.0", result: "0x1", id: 1 });
    const empty = await dispatch(rpc([]), event("rpc", 200, "rpc_error", { invalid: 1 }, true));
    expect(await empty.json()).toEqual({
      jsonrpc: "2.0", id: null, error: { code: -32600, message: "Invalid Request" },
    });
    const setup = await dispatch(rpc({ method: "eth_call" }), event("rpc", 200, "rpc_error", { setup: 1 }));
    expect(await setup.json()).toMatchObject({ error: { code: -32603 } });
  });

  test("one event summarizes a mixed batch without private inputs or setup errors", async () => {
    const body = [
      null,
      { id: "private-id", method: "private-method" },
      { method: "eth_call", params: [{ data: "0xdeadbeef" }] },
      { method: "web3_clientVersion" },
      { method: "eth_chainId" },
    ];
    const env = { EVM_WASM: module, CHAIN_ID: "private-invalid-chain", ALLOW_CUSTOM_RPC: "true" };
    const counts = { ok: 1, invalid: 3, setup: 1 };
    const response = await dispatch(rpc(body), event("rpc", 200, "rpc_error", counts, true), env);
    expect(await response.json()).toMatchObject([
      { error: { code: -32600 } },
      { id: "private-id", error: { code: -32601, message: "Method not found: private-method" } },
      { error: { code: -32602 } },
      { result: expect.any(String) },
      { error: { code: -32000 } },
    ]);
  });

  test("concurrent requests have independent counts and event size stays bounded for large batches", async () => {
    using log = spyOn(console, "log").mockImplementation(() => {});
    const batch = Array.from({ length: 256 }, (_, id) => ({ id, method: `private-method-${id}` }));
    await Promise.all([
      worker.fetch(rpc(batch), { EVM_WASM: module }),
      worker.fetch(rpc({ method: "eth_chainId" }), {}),
    ]);
    expect(log.mock.calls).toHaveLength(2);
    expect(log.mock.calls).toContainEqual([event("rpc", 200, "rpc_error", { invalid: batch.length }, true)]);
    expect(log.mock.calls).toContainEqual([event("rpc", 200, "ok", { ok: 1 })]);
  });

  test("reverts and failed traces count once even when returned as successful RPC results", async () => {
    // Stub just the execution boundary so this runs without a compiled Zig artifact.
    const result = { success: false, gasUsed: 10n, outputHex: "0xdeadbeef" };
    const engine = {
      call: async () => result,
      decodeRevert: () => ({ reason: "private-revert" }),
      createAccessList: async () => ({ accessList: [], result }),
      trace: async () => ({ result, steps: [] }),
      callTrace: async () => ({ result, callFrame: { error: "private-frame" } }),
      flamegraphSvg: async () => ({ result, svg: "private-svg", folded: "" }),
      dispose() {},
      [Symbol.dispose]() {},
    };
    using create = spyOn(sdk, "createEvm").mockResolvedValue(engine as unknown as sdk.GuillotineEvm);
    const call = { bytecode: "0x5f5ffd" };
    const body = [
      ...["eth_call", "eth_estimateGas", "eth_createAccessList"].map(method => ({ method, params: [call] })),
      ...[{}, { tracer: "callTracer" }, { tracer: "flamegraph" }].map(cfg => ({
        method: "debug_traceCall", params: [call, "latest", cfg],
      })),
      { method: "eth_call", params: [{ ...call, gas: "private-invalid-gas" }] },
    ];
    const counts = { reverted: 3, failedTrace: 3, internal: 1 };
    const response = await dispatch(rpc(body), event("rpc", 200, "rpc_error", counts, true), { EVM_WASM: module });
    expect(await response.json()).toMatchObject([
      { error: { code: 3, data: "0xdeadbeef", message: "execution reverted: private-revert" } },
      { error: { code: 3 } },
      { result: { error: "execution reverted" } },
      { result: { failed: true } },
      { result: { error: "private-frame" } },
      { result: { svg: "private-svg" } },
      { error: { code: -32000 } },
    ]);
  });

  test("a failing sink cannot mask responses or unexpected rejections", async () => {
    using log = spyOn(console, "log").mockImplementation(() => { throw new Error("sink failure"); });
    const response = await worker.fetch(rpc({ method: "eth_chainId" }), {});
    expect(await response.json()).toEqual({ jsonrpc: "2.0", id: null, result: "0x1" });
    const failure = new Error("private-exception");
    const env = { get HARDFORK(): string { throw failure; } };
    await expect(worker.fetch(request("/health"), env)).rejects.toBe(failure);
    expect(log.mock.calls).toEqual([
      [event("rpc", 200, "ok", { ok: 1 })],
      [event("health", 500, "internal")],
    ]);
  });
});
