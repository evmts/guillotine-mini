/**
 * Cloudflare Edge EVM Worker backed by `@tevm/guillotine-mini` +
 * `guillotine_mini_core.wasm` + lazy upstream JSON-RPC state injection.
 *
 * Serves `eth_call`, `eth_estimateGas`, `eth_createAccessList`,
 * `debug_traceCall`, and `web3_clientVersion` directly at the edge with zero
 * Node.js dependencies.
 */

import {
  SDK_VERSION,
  createCachedStateProvider,
  createEvm,
  createJsonRpcProvider,
  hexToBytes,
  type AccessListEntry,
  type CallOptions,
  type HardforkName,
  type Hex,
  type PrecompileModuleInput,
  type RpcBlockTag,
  type StateProvider,
  type WasmSource,
} from "../ts/index.ts";
import { compileWasmModule } from "../ts/precompiles.ts";
import { EvmDiagnostics, type RpcOutcome } from "./evm-diagnostics.ts";

export interface EvmWorkerEnv {
  readonly EVM_WASM?: WebAssembly.Module;
  readonly WASM_URL?: string;
  readonly UPSTREAM_RPC_URL?: string;
  readonly HARDFORK?: string;
  readonly CHAIN_ID?: string;
  readonly ALLOW_CUSTOM_RPC?: string;
  readonly [key: string]: unknown;
}

interface JsonRpcRequest {
  readonly jsonrpc?: string;
  readonly id?: string | number | null;
  readonly method: string;
  readonly params?: ReadonlyArray<unknown>;
}

interface RpcCallObject {
  readonly from?: Hex;
  readonly to?: Hex;
  readonly gas?: Hex;
  readonly gasPrice?: Hex;
  readonly value?: Hex;
  readonly data?: Hex;
  readonly input?: Hex;
  readonly bytecode?: Hex;
  readonly accessList?: ReadonlyArray<AccessListEntry>;
}

interface DebugTraceConfig {
  readonly tracer?: string;
  readonly tracerConfig?: {
    readonly onlyTopCall?: boolean;
    readonly withLog?: boolean;
  };
  readonly enableMemory?: boolean;
  readonly disableStack?: boolean;
  readonly disableStorage?: boolean;
  readonly enableReturnData?: boolean;
}

export interface WorkerDispatchOverrides {
  readonly wasm?: WasmSource;
  readonly precompiles?: ReadonlyArray<PrecompileModuleInput>;
  readonly stateProvider?: StateProvider;
}

const CORS_HEADERS: Record<string, string> = {
  "content-type": "application/json; charset=utf-8",
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "GET, POST, OPTIONS",
  "access-control-allow-headers": "content-type, x-rpc-url",
};

const SUPPORTED_METHODS = [
  "eth_call",
  "eth_estimateGas",
  "eth_createAccessList",
  "debug_traceCall",
  "eth_chainId",
  "web3_clientVersion",
] as const;

function parseHexQuantity(value: string | undefined, fallback: bigint): bigint {
  if (!value || value === "0x") return fallback;
  return BigInt(value);
}

function toHexQuantity(value: bigint): Hex {
  return `0x${value.toString(16)}` as Hex;
}

/** Forks whose transactions pay at least the EIP-7623 calldata floor. */
const CALLDATA_FLOOR_FORKS: ReadonlySet<string> = new Set(["prague", "osaka"]);
const ZERO_ADDRESS = `0x${"0".repeat(40)}`;

/** Transaction gas for `executionGas`: intrinsic cost plus execution, at least the calldata floor. */
function transactionGas(callObj: RpcCallObject, hardfork: string, executionGas: bigint): bigint {
  const data = hexToBytes(callObj.data ?? callObj.input ?? "0x");
  let tokens = 0n;
  for (const byte of data) tokens += byte === 0 ? 1n : 4n;
  if (hardfork.toLowerCase() === "amsterdam") return amsterdamTransactionGas(callObj, data.length, tokens, executionGas);
  let gas = 21_000n + 4n * tokens + executionGas;
  for (const entry of callObj.accessList ?? []) gas += 2_400n + 1_900n * BigInt(entry.storageKeys?.length ?? 0);
  const floor = 21_000n + 10n * tokens;
  return CALLDATA_FLOOR_FORKS.has(hardfork.toLowerCase()) && floor > gas ? floor : gas;
}

/**
 * Amsterdam reprices what a call pays before execution: the base charge (EIP-2780), the
 * calldata floor (EIP-7976) and access lists (EIP-7981, EIP-8038). Gas for new state
 * (EIP-8037) is part of `executionGas`.
 */
function amsterdamTransactionGas(callObj: RpcCallObject, dataLength: number, tokens: bigint, executionGas: bigint): bigint {
  let base = 12_000n;
  // A call to oneself pays neither for a second account nor for moving value.
  if (callObj.to?.toLowerCase() !== (callObj.from ?? ZERO_ADDRESS).toLowerCase()) {
    base += 3_000n;
    if (parseHexQuantity(callObj.value, 0n) !== 0n) base += 6_000n;
  }
  let listGas = 0n;
  let listDataGas = 0n;
  for (const entry of callObj.accessList ?? []) {
    const keys = BigInt(entry.storageKeys?.length ?? 0);
    listGas += 2_900n + 2_000n * keys;
    listDataGas += 64n * (20n + 32n * keys);
  }
  const gas = base + 4n * tokens + listGas + listDataGas + executionGas;
  const floor = base + 64n * BigInt(dataLength) + listDataGas;
  return floor > gas ? floor : gas;
}

/**
 * Execution gas limit at which the call succeeds. `used` can be too low: EIP-150 withholds
 * 1/64 of the gas from each nested call, so a proxy needs more than it spends. Bisect as
 * Geth does, to within 1.5%.
 */
async function searchExecutionGas(used: bigint, cap: bigint, succeedsAt: (gas: bigint) => Promise<boolean>): Promise<bigint> {
  if (used === 0n || (await succeedsAt(used))) return used;
  let lo = used;
  let hi = cap;
  while (lo + 1n < hi && (hi - lo) * 1_000n >= hi * 15n) {
    const half = lo + (hi - lo) / 2n;
    const mid = half > lo * 2n ? lo * 2n : half;
    if (await succeedsAt(mid)) hi = mid;
    else lo = mid;
  }
  return hi;
}

function collectPrecompileBindings(env: EvmWorkerEnv): WebAssembly.Module[] {
  const modules: WebAssembly.Module[] = [];
  for (const [key, value] of Object.entries(env)) {
    if (key.startsWith("PRECOMPILE_") && value instanceof WebAssembly.Module) {
      modules.push(value);
    }
  }
  return modules;
}

function buildCallOptions(callObj: RpcCallObject, blockTag: RpcBlockTag): CallOptions {
  const data = callObj.data ?? callObj.input;
  return {
    caller: callObj.from,
    to: callObj.to,
    gas: parseHexQuantity(callObj.gas, 16_777_216n),
    gasPrice: callObj.gasPrice ? parseHexQuantity(callObj.gasPrice, 0n) : undefined,
    value: parseHexQuantity(callObj.value, 0n),
    data,
    bytecode: callObj.bytecode,
    accessList: callObj.accessList ?? undefined,
    blockTag,
  };
}

// Keep execution outcome separate from the wire format. A failed trace still returns a JSON-RPC result.
interface RpcReply {
  readonly outcome: RpcOutcome;
  readonly body: Record<string, unknown>;
}

function rpcOk(
  id: JsonRpcRequest["id"],
  result: unknown,
  outcome: "ok" | "reverted" | "failedTrace" = "ok",
): RpcReply {
  return { outcome, body: { jsonrpc: "2.0", id: id ?? null, result } };
}

function rpcErr(
  outcome: "invalid" | "setup" | "internal" | "reverted",
  id: JsonRpcRequest["id"],
  code: number,
  message: string,
  data?: unknown,
): RpcReply {
  const error = data !== undefined ? { code, message, data } : { code, message };
  return { outcome, body: { jsonrpc: "2.0", id: id ?? null, error } };
}

async function handleSingleRpc(
  req: JsonRpcRequest,
  env: EvmWorkerEnv,
  rpcUrl: string | undefined,
  overrides?: WorkerDispatchOverrides,
): Promise<RpcReply> {
  const id = req.id ?? null;
  if (req.method === "web3_clientVersion") {
    return rpcOk(id, `guillotine-mini/${SDK_VERSION}/wasm32-wasi`);
  }
  if (req.method === "eth_chainId") {
    return rpcOk(id, toHexQuantity(BigInt(env.CHAIN_ID ?? "1")));
  }

  const wasmSource: WasmSource | undefined = overrides?.wasm ?? env.EVM_WASM ?? env.WASM_URL;
  if (!wasmSource) {
    return rpcErr("setup", id, -32603, "EVM WASM binary is not configured (bind EVM_WASM or set WASM_URL)");
  }

  // Reject after the missing-WASM guard (preserves -32603) and before createEvm instantiates anything.
  if (!(SUPPORTED_METHODS as ReadonlyArray<string>).includes(req.method)) {
    return rpcErr("invalid", id, -32601, `Method not found: ${req.method}`);
  }

  const params = req.params ?? [];
  const callObj = (params[0] ?? {}) as RpcCallObject;
  const blockTag = ((params[1] as RpcBlockTag | undefined) ?? "latest");
  const precompiles = overrides?.precompiles ?? collectPrecompileBindings(env);
  const hardfork = (env.HARDFORK ?? "osaka") as HardforkName;

  // The EVM would run a creation as a call to the default target and report plausible nonsense.
  if (!callObj.to && !callObj.bytecode) {
    return rpcErr("invalid", id, -32602, "Contract creation is not supported: `to` is required");
  }

  const upstream = overrides?.stateProvider ?? (rpcUrl ? createJsonRpcProvider(rpcUrl) : undefined);
  const evmOptions = {
    wasm: await compileWasmModule(wasmSource),
    hardfork,
    precompiles,
    // One cache per request: gas probes run on fresh EVMs without repeating upstream reads.
    stateProvider: upstream && createCachedStateProvider(upstream),
    cacheRpc: false,
    blockTag,
    blockContext: { chainId: BigInt(env.CHAIN_ID ?? "1") },
  };
  const evm = await createEvm(evmOptions);

  try {
    const callOpts = buildCallOptions(callObj, blockTag);

    if (req.method === "eth_call") {
      const res = await evm.call(callOpts);
      if (!res.success) {
        const decoded = evm.decodeRevert(res.output);
        const reason = decoded?.reason ? `execution reverted: ${decoded.reason}` : "execution reverted";
        return rpcErr("reverted", id, 3, reason, res.outputHex);
      }
      return rpcOk(id, res.outputHex);
    }

    if (req.method === "eth_estimateGas") {
      const res = await evm.call(callOpts);
      if (!res.success) {
        const decoded = evm.decodeRevert(res.output);
        const reason = decoded?.reason ? `execution reverted: ${decoded.reason}` : "execution reverted";
        return rpcErr("reverted", id, 3, reason, res.outputHex);
      }
      const executionGas = await searchExecutionGas(res.gasUsed, res.gasUsed + res.gasRemaining, async (gas) => {
        // The first run changed its own EVM's state, so probe on a fresh one.
        const probe = await createEvm(evmOptions);
        try {
          return (await probe.call({ ...callOpts, gas })).success;
        } finally {
          probe.dispose();
        }
      });
      return rpcOk(id, toHexQuantity(transactionGas(callObj, hardfork, executionGas)));
    }

    if (req.method === "eth_createAccessList") {
      const { accessList } = await evm.createAccessList(callOpts);
      // Charge both the intrinsic list cost and the execution cost with those slots warm.
      // Discovery can mutate state, so replay on a fresh instance just as gas probes do.
      using replay = await createEvm(evmOptions);
      const result = await replay.call({ ...callOpts, accessList });
      return rpcOk(id, {
        accessList,
        gasUsed: toHexQuantity(transactionGas({ ...callObj, accessList }, hardfork, result.gasUsed)),
        ...(result.success ? {} : { error: "execution reverted" }),
      }, result.success ? "ok" : "reverted");
    }

    if (req.method === "debug_traceCall") {
      const cfg = (params[2] ?? {}) as DebugTraceConfig;
      if (cfg.tracer === "callTracer") {
        const traced = await evm.callTrace(callOpts, {
          onlyTopCall: cfg.tracerConfig?.onlyTopCall,
          withLog: cfg.tracerConfig?.withLog,
        });
        return rpcOk(id, traced.callFrame, traced.result.success ? "ok" : "failedTrace");
      }
      if (cfg.tracer === "flamegraph") {
        const fg = await evm.flamegraphSvg(callOpts);
        const result = { svg: fg.svg, folded: fg.folded, gasUsed: toHexQuantity(fg.result.gasUsed) };
        return rpcOk(id, result, fg.result.success ? "ok" : "failedTrace");
      }
      if (cfg.tracer) return rpcErr("invalid", id, -32602, `Unsupported tracer: ${cfg.tracer}`);
      const traced = await evm.trace(callOpts, {
        enableMemory: cfg.enableMemory,
        disableStack: cfg.disableStack,
        disableStorage: cfg.disableStorage,
        enableReturnData: cfg.enableReturnData,
      });
      return rpcOk(id, {
        gas: Number(traced.result.gasUsed),
        failed: !traced.result.success,
        returnValue: traced.result.outputHex,
        structLogs: traced.steps,
      }, traced.result.success ? "ok" : "failedTrace");
    }

    return rpcErr("invalid", id, -32601, `Method not found: ${req.method}`);
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    return rpcErr("internal", id, -32000, message);
  } finally {
    evm.dispose();
  }
}

/** Answer one request or batch entry. A malformed or failing entry never fails its siblings. */
async function handleRpcEntry(
  entry: unknown,
  diagnostics: EvmDiagnostics,
  env: EvmWorkerEnv,
  rpcUrl: string | undefined,
  overrides?: WorkerDispatchOverrides,
): Promise<Record<string, unknown>> {
  const req = (typeof entry === "object" && entry !== null ? entry : {}) as Partial<JsonRpcRequest>;
  const id = typeof req.id === "string" || typeof req.id === "number" ? req.id : null;
  let reply: RpcReply;
  try {
    reply = typeof req.method === "string"
      ? await handleSingleRpc(req as JsonRpcRequest, env, rpcUrl, overrides)
      : rpcErr("invalid", id, -32600, "Invalid Request");
  } catch (err) {
    // Execution errors are caught inside handleSingleRpc. Setup can fail before an EVM exists.
    reply = rpcErr("setup", id, -32000, err instanceof Error ? err.message : String(err));
  }
  diagnostics.counts[reply.outcome]++;
  return reply.body;
}

export async function handleEvmWorkerRequest(
  request: Request,
  env: EvmWorkerEnv,
  overrides?: WorkerDispatchOverrides,
): Promise<Response> {
  const diagnostics = new EvmDiagnostics();
  let response: Response | undefined;
  try {
    response = await dispatchRequest(request, env, diagnostics, overrides);
    return response;
  } finally {
    diagnostics.emit(response?.status ?? 500);
  }
}

async function dispatchRequest(
  request: Request,
  env: EvmWorkerEnv,
  diagnostics: EvmDiagnostics,
  overrides?: WorkerDispatchOverrides,
): Promise<Response> {
  if (request.method === "OPTIONS") {
    diagnostics.route = "preflight";
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }

  const url = new URL(request.url);
  if (request.method === "GET" && url.pathname === "/readyz") {
    diagnostics.route = "ready";
    // Configuration only. Never fetch or compile the module or contact an upstream for a probe.
    const source = overrides?.wasm ?? env.EVM_WASM ?? env.WASM_URL;
    const wasmConfigured = typeof source === "string" ? source.trim().length > 0 : Boolean(source);
    const status = wasmConfigured ? "ready" : "not_ready";
    return new Response(JSON.stringify({ status, wasmConfigured }), {
      status: wasmConfigured ? 200 : 503,
      headers: CORS_HEADERS,
    });
  }
  if (request.method === "GET" && (url.pathname === "/" || url.pathname === "/health")) {
    diagnostics.route = "health";
    return new Response(
      JSON.stringify({
        status: "ok",
        runtime: `guillotine-mini/${SDK_VERSION}`,
        hardfork: env.HARDFORK ?? "osaka",
        methods: SUPPORTED_METHODS,
      }),
      { status: 200, headers: CORS_HEADERS },
    );
  }

  if (request.method !== "POST") {
    const reply = rpcErr("invalid", null, -32600, "Only POST JSON-RPC requests are supported");
    return new Response(JSON.stringify(reply.body), { status: 405, headers: CORS_HEADERS });
  }

  diagnostics.route = "rpc";
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    const reply = rpcErr("invalid", null, -32700, "Parse error");
    return new Response(JSON.stringify(reply.body), { status: 400, headers: CORS_HEADERS });
  }

  const customRpc = env.ALLOW_CUSTOM_RPC === "true" ? request.headers.get("x-rpc-url") ?? undefined : undefined;
  const rpcUrl = customRpc ?? env.UPSTREAM_RPC_URL;

  const handle = (entry: unknown) => handleRpcEntry(entry, diagnostics, env, rpcUrl, overrides);
  // An empty batch is one invalid request, not an empty list of answers (JSON-RPC 2.0).
  diagnostics.batch = Array.isArray(body);
  const response = Array.isArray(body) && body.length > 0 ? await Promise.all(body.map(handle)) : await handle(body);
  return new Response(JSON.stringify(response), { status: 200, headers: CORS_HEADERS });
}

export default {
  fetch(request: Request, env: EvmWorkerEnv): Promise<Response> {
    return handleEvmWorkerRequest(request, env);
  },
};
