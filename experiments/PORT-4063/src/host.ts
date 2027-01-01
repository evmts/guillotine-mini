/** Runs scenarios on the published `@tevm/guillotine-mini` WASM. */
import { GuillotineEvm, createEvm, type WasmSource } from "@tevm/guillotine-mini";
import { type FrameLayout, LayoutProbe, PROBE } from "./layout.ts";
import { Recorder } from "./recorder.ts";
import type { InputRoot } from "./slice.ts";

export interface Account { readonly code?: string; readonly balance?: bigint; readonly nonce?: bigint; readonly storage?: Readonly<Record<string, bigint>> }
export interface Scenario {
  readonly hardfork: string;
  readonly caller: string;
  readonly to: string;
  readonly data: string;
  readonly value: bigint;
  readonly gas: bigint;
  readonly origin?: string;
  readonly gasPrice?: bigint;
  readonly block?: Readonly<Record<string, bigint>>;
  /** Addresses are lower-case. Storage keys are 32-byte lower-case hex. */
  readonly accounts: Readonly<Record<string, Account>>;
}
export interface Outcome { readonly success: boolean; readonly output: string; readonly gasUsed: bigint }
export interface Recording extends Outcome { readonly recorder: Recorder; readonly ms: number }
export interface MachineState { readonly step: number; readonly pc: number; readonly gas: bigint; readonly address: string; readonly stack: string[]; readonly memory: string }

type Callback = (op: number, fp: number) => number;
type Hex = `0x${string}`;
const hex = (s: string): Hex => s as Hex;
const ignore: Callback = () => 0;

export class Engine {
  private callback: Callback = ignore;
  private readonly evm: GuillotineEvm;
  readonly layout: FrameLayout;

  private constructor(evm: GuillotineEvm, forward: { to: Callback }) {
    this.evm = evm;
    forward.to = (op, fp) => this.callback(op, fp);
    this.layout = this.calibrate();
  }

  static async create(wasm: WasmSource): Promise<Engine> {
    const forward: { to: Callback } = { to: ignore };
    const evm = await createEvm({ wasm, onOpcode: (op, fp) => forward.to(op, fp) });
    return new Engine(evm, forward);
  }

  get memory(): WebAssembly.Memory { return this.evm.bridge.exports.memory; }

  private calibrate(): FrameLayout {
    const probe = new LayoutProbe();
    const accounts = { [PROBE.target]: { code: PROBE.targetCode }, [PROBE.library]: { code: PROBE.libraryCode } };
    const scenario: Scenario = { hardfork: "osaka", caller: PROBE.caller, to: PROBE.target, data: "0x", value: 0n, gas: PROBE.gas, accounts };
    this.execute(scenario, (_op, fp) => {
      probe.observe(new Uint8Array(this.memory.buffer), fp >>> 0);
      return 0;
    });
    return probe.solve();
  }

  /** Execute without instrumentation. */
  run(s: Scenario): Outcome { return this.execute(s, null); }

  /** Execute once and build the dependence graph as it runs. */
  record(s: Scenario): Recording {
    const recorder = new Recorder(this.memory, this.layout, (s.data.length - 2) / 2);
    const t0 = performance.now();
    const outcome = this.execute(s, recorder.onOpcode);
    recorder.finish();
    const ms = performance.now() - t0;
    if (recorder.fault) throw new Error(`recorder stopped: ${recorder.fault}`);
    return { ...outcome, recorder, ms };
  }

  /** Exact interpreter state before `step`, recovered by deterministic re-execution. */
  stateAt(s: Scenario, step: number): MachineState {
    let n = 0;
    let state: MachineState | null = null;
    this.execute(s, (_op, fp) => {
      if (n++ === step) state = this.readState(step, fp >>> 0);
      return 0;
    });
    if (!state) throw new Error(`step ${step} is past the end of the run`);
    return state;
  }

  private readState(step: number, fp: number): MachineState {
    const { layout } = this;
    const view = new DataView(this.memory.buffer);
    const u8 = new Uint8Array(this.memory.buffer);
    const at = (o: number): number => view.getUint32(fp + o, true);
    const show = (b: Uint8Array): string => `0x${Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("")}`;
    const stack = Array.from({ length: at(layout.stackLen) }, (_, i) => {
      const p = at(layout.stackPtr) + i * 32;
      return `0x${BigInt(show(u8.slice(p, p + 32).reverse())).toString(16)}`;
    });
    const mem = at(layout.memPtr);
    return {
      step, pc: at(layout.pc), gas: view.getBigInt64(fp + layout.gas, true), address: show(u8.subarray(fp + layout.address, fp + layout.address + 20)),
      stack, memory: at(layout.memLen) === 0 ? "0x" : show(u8.subarray(mem, mem + at(layout.memLen))),
    };
  }

  private execute(s: Scenario, callback: Callback | null): Outcome {
    const { bridge } = this.evm;
    const api = bridge.exports;
    const name = new TextEncoder().encode(s.hardfork);
    const handle = bridge.withBytes(name, (p, n) => api.evm_create(p, n, 0) >>> 0);
    if (handle === 0) throw new Error(`unknown hardfork ${s.hardfork}`);
    const evm = new GuillotineEvm(bridge, handle, null, "latest", blockOf(s));
    try {
      for (const [address, a] of Object.entries(s.accounts)) {
        if (a.balance) evm.setBalance(hex(address), a.balance);
        if (a.nonce) evm.setNonce(hex(address), a.nonce);
        if (a.code) evm.setCode(hex(address), hex(a.code));
        for (const [slot, v] of Object.entries(a.storage ?? {})) evm.setStorage(hex(address), hex(slot), v);
      }
      this.callback = callback ?? ignore;
      api.evm_set_js_opcode_callbacks_enabled(callback ? 1 : 0);
      const r = evm.callSync({ to: hex(s.to), caller: hex(s.caller), origin: hex(s.origin ?? s.caller), data: hex(s.data), value: s.value, gas: s.gas, gasPrice: s.gasPrice ?? 0n });
      return { success: r.success, output: r.outputHex, gasUsed: r.gasUsed };
    } finally {
      this.callback = ignore;
      api.evm_set_js_opcode_callbacks_enabled(0);
      evm.dispose();
    }
  }
}

const BLOCK_DEFAULTS: Readonly<Record<string, bigint>> = {
  chainId: 1n, blockNumber: 1n, timestamp: 1_720_000_000n, prevRandao: 0n, coinbase: 0n, blockGasLimit: 30_000_000n, baseFee: 0n, blobBaseFee: 0n,
};
function blockOf(s: Scenario): Record<string, bigint | Hex> {
  const b = (k: string): bigint => s.block?.[k] ?? (BLOCK_DEFAULTS[k] as bigint);
  return {
    chainId: b("chainId"), blockNumber: b("blockNumber"), timestamp: b("timestamp"), prevRandao: b("prevRandao"), gasLimit: b("blockGasLimit"),
    baseFee: b("baseFee"), blobBaseFee: b("blobBaseFee"), coinbase: hex(`0x${b("coinbase").toString(16).padStart(40, "0")}`),
  };
}

// ---- reading and editing the inputs that slices end in -----------------------------------------

export const rootBytes = (r: InputRoot): number => (r.kind === "env" ? (["caller", "origin"].includes(r.name) ? 20 : 32) : r.len);

/** Current value of an input, or null when it is not something a caller could set. */
export function readRoot(s: Scenario, r: InputRoot): bigint | null {
  if (r.kind === "calldata") {
    const digits = s.data.slice(2 + r.start * 2, 2 + (r.start + r.len) * 2).padEnd(r.len * 2, "0");
    return digits === "" ? 0n : BigInt(`0x${digits}`);
  }
  if (r.kind === "storage") {
    const word = s.accounts[r.address]?.storage?.[r.slot] ?? 0n;
    return (word >> BigInt(8 * (32 - r.byte - r.len))) & ((1n << BigInt(8 * r.len)) - 1n);
  }
  if (r.name === "gas") return s.gas;
  if (r.name === "value") return s.value;
  if (r.name === "gasPrice") return s.gasPrice ?? 0n;
  if (r.name === "caller") return BigInt(s.caller);
  if (r.name === "origin") return BigInt(s.origin ?? s.caller);
  if (r.name.startsWith("balance:")) return s.accounts[r.name.slice(8)]?.balance ?? 0n;
  return r.name in BLOCK_DEFAULTS ? s.block?.[r.name] ?? (BLOCK_DEFAULTS[r.name] as bigint) : null;
}

export function writeRoot(s: Scenario, r: InputRoot, value: bigint): Scenario {
  if (r.kind === "calldata") {
    if (value < 0n || value >= 1n << BigInt(8 * r.len)) throw new RangeError("calldata value exceeds field");
    const digits = value.toString(16).padStart(r.len * 2, "0");
    return { ...s, data: s.data.slice(0, 2 + r.start * 2).padEnd(2 + r.start * 2, "0") + digits + s.data.slice(2 + (r.start + r.len) * 2) };
  }
  const account = (address: string, change: (a: Account) => Account): Scenario =>
    ({ ...s, accounts: { ...s.accounts, [address]: change(s.accounts[address] ?? {}) } });
  if (r.kind === "storage") {
    const low = BigInt(8 * (32 - r.byte - r.len));
    const field = ((1n << BigInt(8 * r.len)) - 1n) << low;
    const word = s.accounts[r.address]?.storage?.[r.slot] ?? 0n;
    const next = (word & ~field) | (value << low);
    return account(r.address, (a) => ({ ...a, storage: { ...a.storage, [r.slot]: next } }));
  }
  if (r.name === "gas") return { ...s, gas: value };
  if (r.name === "value") return { ...s, value };
  if (r.name === "gasPrice") return { ...s, gasPrice: value };
  if (r.name === "caller") return { ...s, caller: address(value), origin: s.origin ?? s.caller };
  if (r.name === "origin") return { ...s, origin: address(value) };
  if (r.name.startsWith("balance:")) return account(r.name.slice(8), (a) => ({ ...a, balance: value }));
  if (r.name in BLOCK_DEFAULTS) return { ...s, block: { ...s.block, [r.name]: value } };
  throw new Error(`${r.name} cannot be edited`);
}
const address = (v: bigint): string => `0x${v.toString(16).padStart(40, "0")}`;
