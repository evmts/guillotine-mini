/**
 * Ergonomic universal TypeScript/WASM SDK for Guillotine Mini.
 * Zero Node.js dependencies; supports monolithic and modular WASM reactors.
 */
import {
  WasmMemoryBridge, bytesToBigInt, bytesToHex, decodeRevertBytes, encodeUtf8,
  toAddressBytes, toBytes, toWordBytes,
  type BytesInput, type DecodedRevert, type EvmLog, type EvmWasmExports, type Hex, type StorageChange,
} from "./abi.ts";
import {
  createCachedStateProvider, createJsonRpcProvider, driveAsyncExecution, normalizeBlockTag,
  type RpcBlockTag, type StateProvider,
} from "./fork.ts";
import {
  compileWasmModule, createPrecompileImports, instantiatePrecompiles,
  type PrecompileModuleInput, type WasmSource,
} from "./precompiles.ts";
import { createWasiShim, type WasiShimOptions } from "./wasi-shim.ts";

export type { WasmSource };
export type HardforkName =
  | "frontier" | "homestead" | "tangerine_whistle" | "spurious_dragon" | "byzantium" | "constantinople"
  | "petersburg" | "istanbul" | "berlin" | "london" | "merge" | "paris" | "shanghai"
  | "cancun" | "prague" | "osaka" | "amsterdam" | (string & {});

export interface BlockContextOptions {
  readonly chainId: bigint | number; readonly blockNumber: bigint | number; readonly timestamp: bigint | number;
  readonly difficulty: bigint | number; readonly prevRandao: bigint | number | BytesInput; readonly coinbase: BytesInput;
  readonly gasLimit: bigint | number; readonly baseFee: bigint | number; readonly blobBaseFee: bigint | number;
}
export interface AccessListEntry { readonly address: BytesInput; readonly storageKeys?: ReadonlyArray<BytesInput>; }
export interface CallOptions {
  readonly bytecode?: BytesInput; readonly to?: BytesInput; readonly caller?: BytesInput; readonly origin?: BytesInput;
  readonly value?: bigint | number; readonly data?: BytesInput; readonly gas?: bigint | number;
  readonly gasPrice?: bigint | number; readonly accessList?: ReadonlyArray<AccessListEntry>;
  readonly blobHashes?: ReadonlyArray<BytesInput>; readonly blockTag?: RpcBlockTag;
}
export interface CallResult {
  readonly success: boolean; readonly output: Uint8Array; readonly outputHex: Hex;
  readonly gasUsed: bigint; readonly gasRemaining: bigint; readonly gasRefund: bigint;
  readonly logs: ReadonlyArray<EvmLog>; readonly storageChanges: ReadonlyArray<StorageChange>;
  readonly stateChangesJson?: string | null;
}
export interface TraceOptions { readonly enableMemory?: boolean; readonly disableStack?: boolean; readonly disableStorage?: boolean; readonly enableReturnData?: boolean; }
export interface Eip3155TraceResult { readonly result: CallResult; readonly rawJsonl: string; readonly steps: ReadonlyArray<Record<string, unknown>>; readonly summary: Record<string, unknown> | null; }
export interface CallTraceOptions { readonly onlyTopCall?: boolean; readonly withLog?: boolean; }
export interface CallTraceResult { readonly result: CallResult; readonly callFrame: Record<string, unknown> | null; }
export interface CreateAccessListResult { readonly result: CallResult; readonly accessList: ReadonlyArray<{ readonly address: Hex; readonly storageKeys: ReadonlyArray<Hex> }>; }
export interface FlamegraphResult { readonly result: CallResult; readonly svg: string; readonly folded: string; }
export interface CreateEvmOptions {
  readonly wasm: WasmSource; readonly hardfork?: HardforkName; readonly logLevel?: 0 | 1 | 2 | 3 | 4;
  readonly precompiles?: ReadonlyArray<PrecompileModuleInput>; readonly rpcUrl?: string;
  readonly stateProvider?: StateProvider; readonly blockTag?: RpcBlockTag; readonly cacheRpc?: boolean;
  readonly blockContext?: Partial<BlockContextOptions>;
  readonly onOpcode?: (opcode: number, framePtr: number) => number;
  readonly onPrecompile?: (a: number, i: number, n: number, g: bigint, ol: number, op: number, gu: number) => number;
  readonly wasi?: WasiShimOptions;
}

const ZERO_ADDRESS: Hex = "0x0000000000000000000000000000000000000000";
const DEFAULT_TARGET: Hex = "0x0000000000000000000000000000000000000200";
const assertOk = (flag: number, op: string): void => { if (flag === 0) throw new Error(`${op} failed`); };

export class GuillotineEvm {
  readonly bridge: WasmMemoryBridge;
  private handle: number;
  private disposed = false;
  private provider: StateProvider | null;
  private defaultBlockTag: RpcBlockTag;
  private origin: BytesInput | undefined;
  private gasPrice: bigint | number = 0n;
  private accessList: ReadonlyArray<AccessListEntry> = [];
  private blobHashes: ReadonlyArray<BytesInput> = [];
  /** Setter values the previous call replaced with its own options. */
  private readonly overridden = { origin: false, gasPrice: false, accessList: false, blobHashes: false };
  /** Settles when the last queued execution finishes; null while idle. Never rejects. */
  private busy: Promise<void> | null = null;
  private blockCtx: BlockContextOptions = {
    chainId: 1n, blockNumber: 1n, timestamp: 1_720_000_000n, difficulty: 0n,
    prevRandao: 0n, coinbase: ZERO_ADDRESS, gasLimit: 30_000_000n, baseFee: 0n, blobBaseFee: 0n,
  };

  constructor(bridge: WasmMemoryBridge, handle: number, provider: StateProvider | null, blockTag: RpcBlockTag, initialBlock?: Partial<BlockContextOptions>) {
    this.bridge = bridge;
    this.handle = handle;
    this.provider = provider;
    this.defaultBlockTag = blockTag;
    if (provider) assertOk(bridge.exports.evm_enable_storage_injector(handle), "evm_enable_storage_injector");
    this.setBlockContext(initialBlock ?? {});
  }

  private assertLive(): number {
    if (this.disposed || this.handle === 0) throw new Error("GuillotineEvm instance has been disposed");
    return this.handle;
  }

  private assertIdle(): void {
    this.assertLive();
    if (this.busy) throw new Error("GuillotineEvm instance is busy. Await pending calls before synchronous access.");
  }

  setBalance(address: BytesInput, balance: bigint | number): void {
    this.assertIdle();
    const h = this.assertLive();
    this.bridge.withBytes(toAddressBytes(address), (a) =>
      this.bridge.withBytes(toWordBytes(balance), (b) => assertOk(this.bridge.exports.evm_set_balance(h, a, b), "evm_set_balance")));
  }
  setCode(address: BytesInput, code: BytesInput): void {
    this.assertIdle();
    const h = this.assertLive();
    this.bridge.withBytes(toAddressBytes(address), (a) =>
      this.bridge.withBytes(toBytes(code), (c, n) => assertOk(this.bridge.exports.evm_set_code(h, a, c, n), "evm_set_code")));
  }
  setStorage(address: BytesInput, slot: bigint | number | BytesInput, value: bigint | number | BytesInput): void {
    this.assertIdle();
    const h = this.assertLive();
    this.bridge.withBytes(toAddressBytes(address), (a) =>
      this.bridge.withBytes(toWordBytes(slot), (s) =>
        this.bridge.withBytes(toWordBytes(value), (v) => assertOk(this.bridge.exports.evm_set_storage(h, a, s, v), "evm_set_storage"))));
  }
  getStorage(address: BytesInput, slot: bigint | number | BytesInput): bigint {
    this.assertIdle();
    const h = this.assertLive();
    return this.bridge.withBytes(toAddressBytes(address), (a) =>
      this.bridge.withBytes(toWordBytes(slot), (s) =>
        this.bridge.withAlloc(32, (out) => {
          assertOk(this.bridge.exports.evm_get_storage(h, a, s, out), "evm_get_storage");
          return bytesToBigInt(this.bridge.readBytes(out, 32));
        })));
  }
  setNonce(address: BytesInput, nonce: bigint | number): void {
    this.assertIdle();
    const h = this.assertLive();
    this.bridge.withBytes(toAddressBytes(address), (a) => assertOk(this.bridge.exports.evm_set_nonce(h, a, BigInt(nonce)), "evm_set_nonce"));
  }
  /** Default ORIGIN for every call. `CallOptions.origin` overrides it for one call. */
  setOrigin(origin: BytesInput): void {
    this.assertIdle();
    this.applyOrigin(origin);
    this.origin = origin;
  }
  private applyOrigin(origin: BytesInput): void {
    const h = this.assertLive();
    this.bridge.withBytes(toAddressBytes(origin), (p) => assertOk(this.bridge.exports.evm_set_origin(h, p), "evm_set_origin"));
  }
  /** Default GASPRICE for every call. `CallOptions.gasPrice` overrides it for one call. */
  setGasPrice(gasPrice: bigint | number): void {
    this.assertIdle();
    this.applyGasPrice(gasPrice);
    this.gasPrice = gasPrice;
  }
  private applyGasPrice(gasPrice: bigint | number): void {
    const h = this.assertLive();
    this.bridge.withBytes(toWordBytes(gasPrice), (p) => assertOk(this.bridge.exports.evm_set_gas_price(h, p), "evm_set_gas_price"));
  }
  setBlockContext(ctx: Partial<BlockContextOptions>): void {
    this.assertIdle();
    this.applyBlockContext(ctx);
  }
  private applyBlockContext(ctx: Partial<BlockContextOptions>): void {
    const h = this.assertLive();
    const b = { ...this.blockCtx, ...ctx };
    const buf = new Uint8Array(180);
    buf.set(toWordBytes(b.chainId), 0); buf.set(toWordBytes(b.difficulty), 32);
    buf.set(toWordBytes(b.prevRandao), 64); buf.set(toWordBytes(b.baseFee), 96);
    buf.set(toWordBytes(b.blobBaseFee), 128); buf.set(toAddressBytes(b.coinbase), 160);
    this.bridge.withBytes(buf, (p) => assertOk(
      this.bridge.exports.evm_set_blockchain_context(h, p, BigInt(b.blockNumber), BigInt(b.timestamp), p + 32, p + 64, p + 160, BigInt(b.gasLimit), p + 96, p + 128),
      "evm_set_blockchain_context",
    ));
    // Keep the merged context only once the EVM accepted it, so a bad field cannot stick.
    this.blockCtx = b;
  }
  /** Default access list for every call. `CallOptions.accessList` overrides it for one call. */
  setAccessList(entries: ReadonlyArray<AccessListEntry>): void {
    this.assertIdle();
    this.applyAccessList(entries);
    this.accessList = [...entries];
  }
  private applyAccessList(entries: ReadonlyArray<AccessListEntry>): void {
    const h = this.assertLive();
    const api = this.bridge.exports;
    if (entries.length === 0) { api.evm_set_access_list_addresses(h, 0, 0); api.evm_set_access_list_storage_keys(h, 0, 0, 0); return; }
    const addrs = new Uint8Array(entries.length * 20);
    const pairs: Array<{ addr: Uint8Array; slot: Uint8Array }> = [];
    entries.forEach((e, i) => {
      const a = toAddressBytes(e.address);
      addrs.set(a, i * 20);
      for (const s of e.storageKeys ?? []) pairs.push({ addr: a, slot: toWordBytes(s) });
    });
    this.bridge.withBytes(addrs, (p) => assertOk(api.evm_set_access_list_addresses(h, p, entries.length), "evm_set_access_list_addresses"));
    if (pairs.length === 0) { api.evm_set_access_list_storage_keys(h, 0, 0, 0); return; }
    const kAddrs = new Uint8Array(pairs.length * 20);
    const kSlots = new Uint8Array(pairs.length * 32);
    pairs.forEach((kp, i) => { kAddrs.set(kp.addr, i * 20); kSlots.set(kp.slot, i * 32); });
    this.bridge.withBytes(kAddrs, (ap) => this.bridge.withBytes(kSlots, (sp) =>
      assertOk(api.evm_set_access_list_storage_keys(h, ap, sp, pairs.length), "evm_set_access_list_storage_keys")));
  }
  /** Default blob hashes for every call. `CallOptions.blobHashes` overrides them for one call. */
  setBlobHashes(hashes: ReadonlyArray<BytesInput>): void {
    this.assertIdle();
    this.applyBlobHashes(hashes);
    this.blobHashes = [...hashes];
  }
  private applyBlobHashes(hashes: ReadonlyArray<BytesInput>): void {
    const h = this.assertLive();
    if (hashes.length === 0) { this.bridge.exports.evm_set_blob_hashes(h, 0, 0); return; }
    const packed = new Uint8Array(hashes.length * 32);
    hashes.forEach((hash, i) => packed.set(toWordBytes(hash), i * 32));
    this.bridge.withBytes(packed, (p) => assertOk(this.bridge.exports.evm_set_blob_hashes(h, p, hashes.length), "evm_set_blob_hashes"));
  }

  /** Apply this call's options and restore the setter values the previous call overrode. */
  private applyCallEnvironment(params: CallOptions): void {
    const o = this.overridden;
    if (params.origin !== undefined || o.origin) {
      this.applyOrigin(params.origin ?? this.origin ?? params.caller ?? ZERO_ADDRESS);
      // The EVM cannot return to "origin is the caller", so without a setter value keep following it.
      o.origin = params.origin !== undefined || this.origin === undefined;
    }
    if (params.gasPrice !== undefined || o.gasPrice) {
      this.applyGasPrice(params.gasPrice ?? this.gasPrice);
      o.gasPrice = params.gasPrice !== undefined;
    }
    if (params.accessList !== undefined || o.accessList) {
      this.applyAccessList(params.accessList ?? this.accessList);
      o.accessList = params.accessList !== undefined;
    }
    if (params.blobHashes !== undefined || o.blobHashes) {
      this.applyBlobHashes(params.blobHashes ?? this.blobHashes);
      o.blobHashes = params.blobHashes !== undefined;
    }
  }
  private configureCall(params: CallOptions): void {
    const h = this.assertLive();
    const api = this.bridge.exports;
    this.applyCallEnvironment(params);
    if (params.bytecode !== undefined) this.bridge.withBytes(toBytes(params.bytecode), (p, n) => assertOk(api.evm_set_bytecode(h, p, n), "evm_set_bytecode"));
    else api.evm_set_bytecode(h, 0, 0);
    const fixed = new Uint8Array(72);
    fixed.set(toAddressBytes(params.caller ?? ZERO_ADDRESS), 0); fixed.set(toAddressBytes(params.to ?? DEFAULT_TARGET), 20); fixed.set(toWordBytes(params.value ?? 0n), 40);
    this.bridge.withBytes(fixed, (fp) => this.bridge.withBytes(toBytes(params.data), (dp, dn) =>
      assertOk(api.evm_set_execution_context(h, BigInt(params.gas ?? 1_000_000n), fp, fp + 20, fp + 40, dp, dn), "evm_set_execution_context")));
  }
  private readResult(stateChangesJson?: string | null): CallResult {
    const h = this.assertLive();
    const api = this.bridge.exports;
    const output = this.bridge.readBytesGetter(h, api.evm_get_output_len, api.evm_get_output);
    return {
      success: api.evm_is_success(h) !== 0, output, outputHex: bytesToHex(output),
      gasUsed: api.evm_get_gas_used(h), gasRemaining: api.evm_get_gas_remaining(h), gasRefund: api.evm_get_gas_refund(h),
      logs: this.bridge.readLogs(h), storageChanges: this.bridge.readStorageChanges(h),
      ...(stateChangesJson !== undefined ? { stateChangesJson } : {}),
    };
  }

  callSync(params: CallOptions): CallResult {
    this.assertIdle();
    return this.executeSync(params);
  }
  private executeSync(params: CallOptions): CallResult {
    const h = this.assertLive();
    this.configureCall(params);
    this.bridge.exports.evm_execute(h);
    return this.readResult();
  }
  /**
   * Run executions one at a time, in call order. A handle holds one transaction, and starting
   * another cancels it, so overlapping calls would answer and read each other's execution.
   * An idle instance starts `run` synchronously.
   */
  private exclusive<T>(run: () => Promise<T>): Promise<T> {
    // Reserve the handle before invoking provider code, even if the provider re-enters us.
    const previous = this.busy;
    let done!: () => void;
    const settled = new Promise<void>((resolve) => { done = resolve; });
    this.busy = settled;
    const task = previous ? previous.then(run) : run();
    const release = (): void => {
      if (this.busy === settled) this.busy = null;
      done();
    };
    void task.then(release, release);
    return task;
  }
  /** Execute with an observer enabled and read it before another execution replaces it. */
  private observe<T>(
    params: CallOptions, enable: (h: number) => void, read: (h: number, result: CallResult) => T, disable?: (h: number) => void,
  ): Promise<T> {
    return this.exclusive(async () => {
      const h = this.assertLive();
      enable(h);
      try {
        // Without a provider there is nothing to await: read in the same turn as the execution.
        return read(h, this.provider ? await this.callFork(params, this.provider) : this.executeSync(params));
      } finally { disable?.(h); }
    });
  }
  call(params: CallOptions): Promise<CallResult> {
    return this.exclusive(async () => this.provider ? this.callFork(params, this.provider) : this.executeSync(params));
  }
  private async callFork(params: CallOptions, provider: StateProvider): Promise<CallResult> {
    const h = this.assertLive();
    const rawTag = params.blockTag ?? this.defaultBlockTag;
    const blockTag = normalizeBlockTag(rawTag);
    if (provider.getBlockByNumber) {
      const hdr = await provider.getBlockByNumber(blockTag);
      if (hdr) this.applyBlockContext({ blockNumber: hdr.number, timestamp: hdr.timestamp, gasLimit: hdr.gasLimit, baseFee: hdr.baseFeePerGas, coinbase: hdr.coinbase, prevRandao: hdr.prevRandao });
    }
    this.configureCall(params);
    try {
      const outcome = await driveAsyncExecution(this.bridge, h, provider, { blockTag: rawTag });
      return this.readResult(outcome.stateChangesJson);
    } catch (error) {
      try { this.cancelSuspended(h); } catch { /* report the original failure */ }
      throw error;
    }
  }
  /**
   * Cancel a transaction left suspended on a data request. The C API rolls one back only when
   * the next call starts, and until then it rejects the block and transaction setters that
   * the next call needs. So start a call that cannot run: a transfer the caller cannot pay for
   * fails before it touches any state.
   */
  private cancelSuspended(h: number): void {
    const context = new Uint8Array(72).fill(0xff, 40); // zero caller, zero target, value 2^256-1
    this.bridge.withBytes(context, (p) => {
      const api = this.bridge.exports;
      if (api.evm_set_execution_context(h, 0n, p, p + 20, p + 40, 0, 0) !== 0) api.evm_execute(h);
    });
  }
  trace(params: CallOptions, opts: TraceOptions = {}): Promise<Eip3155TraceResult> {
    const api = this.bridge.exports;
    return this.observe(
      params,
      (h) => api.evm_enable_tracing(h, opts.enableMemory ? 1 : 0, opts.disableStack ? 1 : 0, opts.disableStorage ? 1 : 0, opts.enableReturnData ? 1 : 0),
      (h, result) => {
        const rawJsonl = this.bridge.readTextGetter(h, api.evm_get_trace_json_len, api.evm_get_trace_json);
        const parsed = rawJsonl.trim() ? rawJsonl.trim().split("\n").map((l) => JSON.parse(l) as Record<string, unknown>) : [];
        const summary = parsed.length > 0 && "pass" in (parsed[parsed.length - 1] ?? {}) ? parsed.pop() ?? null : null;
        return { result, rawJsonl, steps: parsed, summary };
      },
      (h) => api.evm_disable_tracing(h),
    );
  }
  callTrace(params: CallOptions, opts: CallTraceOptions = {}): Promise<CallTraceResult> {
    const api = this.bridge.exports;
    return this.observe(
      params,
      (h) => api.evm_enable_call_tracer(h, opts.onlyTopCall ? 1 : 0, opts.withLog ? 1 : 0),
      (h, result) => {
        const raw = this.bridge.readTextGetter(h, api.evm_get_call_trace_json_len, api.evm_get_call_trace_json);
        return { result, callFrame: raw ? (JSON.parse(raw) as Record<string, unknown>) : null };
      },
    );
  }
  createAccessList(params: CallOptions): Promise<CreateAccessListResult> {
    const api = this.bridge.exports;
    return this.observe(
      params,
      (h) => api.evm_enable_access_list_tracker(h),
      (h, result) => {
        const raw = this.bridge.readTextGetter(h, api.evm_get_access_list_json_len, api.evm_get_access_list_json);
        const accessList = raw ? (JSON.parse(raw) as CreateAccessListResult["accessList"]) : [];
        return { result, accessList };
      },
    );
  }
  flamegraphSvg(params: CallOptions, opts: { readonly compactAddresses?: boolean } = {}): Promise<FlamegraphResult> {
    const { evm_enable_flamegraph: enable, evm_get_flamegraph_svg_len: svgLen, evm_get_flamegraph_svg: getSvg,
      evm_get_flamegraph_folded_len: foldedLen, evm_get_flamegraph_folded: getFolded } = this.bridge.exports;
    return this.observe(
      params,
      (h) => {
        if (!enable || !svgLen || !getSvg) throw new Error("WASM binary does not export evm_enable_flamegraph / evm_get_flamegraph_svg");
        enable(h, opts.compactAddresses ? 1 : 0);
      },
      (h, result) => ({
        result,
        svg: svgLen && getSvg ? this.bridge.readTextGetter(h, svgLen, getSvg) : "",
        folded: foldedLen && getFolded ? this.bridge.readTextGetter(h, foldedLen, getFolded) : "",
      }),
    );
  }
  /** Decode `output`, or the last execution when omitted. Null when that execution succeeded. */
  decodeRevert(output?: BytesInput): DecodedRevert | null {
    if (output !== undefined) return decodeRevertBytes(toBytes(output));
    const h = this.assertLive();
    const api = this.bridge.exports;
    // A successful call's return data is not revert data.
    if (api.evm_is_success(h) !== 0) return null;
    if (api.evm_decode_revert_json_len && api.evm_decode_revert_json) {
      const rawJson = this.bridge.readTextGetter(h, api.evm_decode_revert_json_len, api.evm_decode_revert_json);
      if (rawJson) {
        const decoded = JSON.parse(rawJson) as DecodedRevert & { readonly code?: Hex };
        return decoded.kind === "panic" && decoded.code !== undefined ? { ...decoded, panicCode: Number(decoded.code) } : decoded;
      }
    }
    const lastOutput = this.bridge.readBytesGetter(h, api.evm_get_output_len, api.evm_get_output);
    return lastOutput.length === 0 ? null : decodeRevertBytes(lastOutput);
  }
  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    const handle = this.handle;
    this.handle = 0;
    if (handle === 0) return;
    const destroy = (): void => this.bridge.exports.evm_destroy(handle);
    // An execution waiting on its state provider resumes this handle. Free it after that.
    if (this.busy) void this.busy.then(destroy);
    else destroy();
  }
  [Symbol.dispose](): void { this.dispose(); }
}

export async function createEvm(options: CreateEvmOptions): Promise<GuillotineEvm> {
  const [mod, precompiles] = await Promise.all([
    compileWasmModule(options.wasm),
    options.precompiles ? instantiatePrecompiles(options.precompiles, options.wasi) : Promise.resolve([]),
  ]);
  const wasi = createWasiShim(options.wasi);
  let instanceRef: WebAssembly.Instance | null = null;
  const instance = await WebAssembly.instantiate(mod, {
    wasi_snapshot_preview1: wasi.wasiImport,
    env: { js_opcode_callback: options.onOpcode ?? (() => 0), js_precompile_callback: options.onPrecompile ?? (() => 0) },
    precompiles: createPrecompileImports(() => {
      const mem = instanceRef?.exports.memory;
      if (!(mem instanceof WebAssembly.Memory)) throw new Error("Core WASM memory unavailable");
      return mem;
    }, precompiles),
  });
  instanceRef = instance;
  wasi.initialize(instance);
  const bridge = new WasmMemoryBridge(instance.exports as unknown as EvmWasmExports);
  if (options.onOpcode) bridge.exports.evm_set_js_opcode_callbacks_enabled(1);
  const forkName = options.hardfork ?? "osaka";
  const handle = bridge.withBytes(encodeUtf8(forkName), (p, n) => bridge.exports.evm_create(p, n, options.logLevel ?? 0) >>> 0);
  if (handle === 0) throw new Error(`Failed to create Guillotine EVM for hardfork "${forkName}"`);
  let provider: StateProvider | null = options.stateProvider ?? (options.rpcUrl ? createJsonRpcProvider(options.rpcUrl) : null);
  if (provider && (options.cacheRpc ?? true)) provider = createCachedStateProvider(provider);
  return new GuillotineEvm(bridge, handle, provider, options.blockTag ?? "latest", options.blockContext);
}
