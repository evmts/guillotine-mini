/**
 * Builds the dependence graph while the real EVM runs.
 *
 * The WASM interpreter stays the only source of truth: this class never computes an EVM result.
 * It reads operands before each opcode, tracks where every byte came from, and cross-checks its
 * shadow stack height and return-data length against the interpreter at every step.
 */
import { ADDRESS_DEP, Graph, Kind, NO_NODE, Shadow, ZERO_NODE, packRun } from "./graph.ts";
import type { FrameLayout } from "./layout.ts";
import { NAMES, POPS, PUSHES } from "./opcodes.ts";

const CALLDATA_NODE = 1;
const CODE_NODE = 2;
/** Ranges past this cannot be paid for and make the opcode fail, so no effect is recorded. */
const HUGE = 1 << 26;

export interface StorageRoot { readonly address: string; readonly slot: string; readonly slotNode: number; readonly transient: boolean }
export interface CalldataRoot { readonly start: number; readonly len: number }

interface PendingCall {
  readonly op: number; readonly step: number; readonly input: Shadow; readonly outOff: number; readonly outLen: number;
  readonly to: number; readonly value: number; readonly inputLen: number;
}
export interface FrameInfo {
  readonly id: number; readonly parent: number; readonly callStep: number; readonly address: string; readonly codeAddress: string;
  /** Newest input-dependent branch, linked backwards through `Graph.aux`. */
  lastBranch: number; lastStep: number; ok: boolean; readonly initcode: boolean;
}
interface LiveFrame {
  readonly info: FrameInfo; readonly fp: number; readonly stack: Int32Array; readonly memory: Shadow;
  readonly calldata: Shadow | null; readonly calldataLen: number; readonly lenNode: number; readonly initcode: Shadow | null;
  readonly caller: number; readonly value: number; readonly journal: number;
  sp: number; result: number; call: PendingCall | null; returned: Shadow; output: Shadow;
}
const EMPTY = new Shadow(1);

export class Recorder {
  readonly graph = new Graph();
  readonly frames: FrameInfo[] = [];
  readonly storageRoots: StorageRoot[] = [];
  readonly calldataRoots: CalldataRoot[] = [];
  readonly envNames: string[] = [];
  readonly preimages = new Map<number, Uint8Array>();
  /** Input-dependent branches, jump targets and effect addresses: everything that steers the run. */
  readonly steering: number[] = [];
  readonly writes: Array<{ step: number; key: string; node: number }> = [];
  /** Outside state the run looked at, so callers can tell whether they supplied all of it. */
  readonly touched = { slots: new Set<string>(), code: new Set<string>(), balances: new Set<string>() };
  fault: string | null = null;
  output: Shadow = EMPTY;

  private readonly layout: FrameLayout;
  private readonly memory: WebAssembly.Memory;
  private readonly live: LiveFrame[] = [];
  private readonly env = new Map<string, number>();
  private readonly cdWords = new Map<number, number>();
  private readonly storage = new Map<string, number>();
  private readonly journal: Array<[string, number | undefined]> = [];
  private readonly calldataLen: number;
  private u8: Uint8Array;
  private u32: Uint32Array;
  private view: DataView;
  private sp = 0;
  /** The frame that just finished under the current caller. */
  private childOf: LiveFrame | null = null;

  constructor(memory: WebAssembly.Memory, layout: FrameLayout, calldataLen: number) {
    this.memory = memory;
    this.layout = layout;
    this.calldataLen = calldataLen;
    this.u8 = new Uint8Array(memory.buffer);
    this.u32 = new Uint32Array(memory.buffer);
    this.view = new DataView(memory.buffer);
    this.graph.addNode(Kind.Const, 0, 0, -1, 0);
    this.graph.addNode(Kind.Calldata, 0, 1, -1, -1);
    this.graph.addNode(Kind.Const, 0, 0, -1, 0);
  }

  /** The opcode callback. Must never throw through WebAssembly. */
  readonly onOpcode = (op: number, fp: number): number => {
    if (this.fault === null) {
      try {
        this.observe(op, fp >>> 0);
      } catch (error) {
        this.fault = error instanceof Error ? error.message : String(error);
      }
    }
    return 0;
  };

  finish(): void {
    const top = this.live[0];
    if (top) this.output = top.output;
    for (const f of this.live) f.info.ok = this.endedWell(f);
  }

  storageNode(address: string, slot: string): number | undefined { return this.storage.get(`${address}|${slot}`); }

  private observe(op: number, fp: number): void {
    if (this.u8.buffer !== this.memory.buffer) {
      this.u8 = new Uint8Array(this.memory.buffer);
      this.u32 = new Uint32Array(this.memory.buffer);
      this.view = new DataView(this.memory.buffer);
    }
    const f = this.enter(fp);
    const { layout, graph } = this;
    const height = this.u32[(fp + layout.stackLen) >> 2] as number;
    this.sp = ((this.u32[(fp + layout.stackPtr) >> 2] as number) >> 2) + height * 8;
    if (f.call) this.settleCall(f, height);
    if (f.result !== NO_NODE) this.capture(f.result);
    f.result = NO_NODE;
    if (height !== f.sp) throw new Error(`desync at step ${graph.steps}: stack ${height}, shadow ${f.sp}`);
    const gas = Number(this.view.getBigInt64(fp + layout.gas, true));
    const step = graph.addStep(op, this.u32[(fp + layout.pc) >> 2] as number, f.info.id, gas);
    f.info.lastStep = step;
    if (f.sp >= (POPS[op] as number)) this.apply(f, op, step);
  }

  /** Copy the value now on top of the interpreter stack into a node. */
  private capture(node: number): void {
    const { value } = this.graph;
    for (let i = 0, from = this.sp - 8, to = node * 8; i < 8; i++) value[to + i] = this.u32[from + i] as number;
  }

  /** Stack operand as a small integer, or HUGE when it does not fit. */
  private num(depth: number): number {
    const at = this.sp - 8 * (depth + 1);
    for (let i = 1; i < 8; i++) if (this.u32[at + i] !== 0) return HUGE;
    return Math.min(this.u32[at] as number, HUGE);
  }

  private hexOperand(depth: number): string {
    let s = "";
    for (let i = 7, at = this.sp - 8 * (depth + 1); i >= 0; i--) s += (this.u32[at + i] as number).toString(16).padStart(8, "0");
    return `0x${s}`;
  }

  private addressAt(at: number): string {
    return `0x${Array.from(this.u8.subarray(at, at + 20), (b) => b.toString(16).padStart(2, "0")).join("")}`;
  }

  // ---- frames ------------------------------------------------------------------------------

  private enter(fp: number): LiveFrame {
    const { live } = this;
    const top = live[live.length - 1];
    if (top && top.fp === fp) return top;
    for (let i = live.length - 2; i >= 0; i--) {
      if ((live[i] as LiveFrame).fp !== fp) continue;
      while (live.length > i + 1) this.leave(live.pop() as LiveFrame);
      return live[i] as LiveFrame;
    }
    if (top && !top.call) throw new Error("a frame started without a call");
    return this.open(fp, top);
  }

  private open(fp: number, parent: LiveFrame | undefined): LiveFrame {
    const call = parent?.call ?? null;
    const create = call !== null && (call.op === 0xf0 || call.op === 0xf5);
    const inherits = call?.op === 0xf4;
    const info: FrameInfo = {
      id: this.frames.length, parent: parent?.info.id ?? -1, callStep: call?.step ?? -1,
      address: this.addressAt(fp + this.layout.address), codeAddress: this.addressAt(fp + this.layout.codeAddress),
      lastBranch: NO_NODE, lastStep: -1, ok: false, initcode: create,
    };
    this.frames.push(info);
    const f: LiveFrame = {
      info, fp, stack: new Int32Array(1025), memory: new Shadow(1024),
      calldata: parent && call ? (create ? EMPTY : call.input) : null,
      calldataLen: parent && call ? (create ? 0 : call.input.length) : this.calldataLen,
      lenNode: call ? call.inputLen : NO_NODE, initcode: create && call ? call.input : null,
      caller: parent ? (inherits ? parent.caller : ZERO_NODE) : this.envNode("caller"),
      value: parent && call ? (inherits ? parent.value : call.value) : this.envNode("value"),
      journal: this.journal.length, sp: 0, result: NO_NODE, call: null, returned: EMPTY, output: EMPTY,
    };
    this.live.push(f);
    return f;
  }

  private endedWell(f: LiveFrame): boolean {
    const op = this.graph.stepOp[f.info.lastStep] as number;
    return op === 0xf3 || op === 0x00 || op === 0xff;
  }

  private leave(child: LiveFrame): void {
    child.info.ok = this.endedWell(child);
    const parent = this.live[this.live.length - 1] as LiveFrame;
    parent.returned = child.output;
    if (parent.call) this.childOf = child;
  }
  /** The caller resumed: attribute the success flag, return data and output copy. */
  private settleCall(f: LiveFrame, height: number): void {
    const call = f.call as PendingCall;
    const child = this.childOf;
    this.childOf = null;
    f.call = null;
    const g = this.graph;
    const create = call.op === 0xf0 || call.op === 0xf5;
    let success = false;
    if (height > 0) for (let i = 1; i <= 8; i++) if (this.u32[this.sp - i] !== 0) success = true;
    const have = this.u32[(f.fp + this.layout.returnLen) >> 2] as number;
    if (child) {
      child.info.ok = success;
      if (!success) this.rollback(child.journal);
      f.returned = create && success ? EMPTY : child.output;
      if (f.returned.length !== have) throw new Error(`desync: return data ${have}, shadow ${f.returned.length}`);
    } else {
      f.returned = have === 0 ? EMPTY : this.opaque(call, have);
    }
    const gas = child && !success && !this.stoppedByCode(child) ? this.envNode("gas") : NO_NODE;
    const result = g.addNode(Kind.CallResult, call.op, 0, call.step, child ? child.info.id : -1);
    const cause = child && !success ? child.info.lastBranch : NO_NODE;
    if (cause !== NO_NODE) g.addDep(cause, 0);
    if (gas !== NO_NODE) g.addDep(gas, 0);
    if (!child && !success && g.tainted[call.value] === 1) g.addDep(call.value, 0);
    if (g.tainted[call.to] === 1) g.addDep(call.to, ADDRESS_DEP);
    f.stack[f.sp - 1] = result;
    g.stepNode[call.step] = result;
    this.capture(result);
    if (!create) f.memory.copy(call.outOff, f.returned, 0, Math.min(call.outLen, have));
  }

  private stoppedByCode(f: LiveFrame): boolean {
    const op = this.graph.stepOp[f.info.lastStep] as number;
    return op === 0xfd || op === 0xfe;
  }

  /** Return data from a precompile depends on all of its input. */
  private opaque(call: PendingCall, len: number): Shadow {
    this.graph.addNode(Kind.Op, call.op, 0, call.step, -1);
    this.addRuns(call.input, 0, call.input.length, false);
    const node = this.graph.count - 1;
    const out = new Shadow(len);
    for (let at = 0; at < len; at += 32) out.fill(at, Math.min(32, len - at), node, 0);
    return out;
  }

  private rollback(mark: number): void {
    while (this.journal.length > mark) {
      const [key, previous] = this.journal.pop() as [string, number | undefined];
      if (previous === undefined) this.storage.delete(key);
      else this.storage.set(key, previous);
    }
  }

  // ---- nodes -------------------------------------------------------------------------------

  private envNode(name: string): number {
    const known = this.env.get(name);
    if (known !== undefined) return known;
    const node = this.graph.addNode(Kind.Env, 0, 1, this.graph.steps - 1, this.envNames.length);
    this.envNames.push(name);
    this.env.set(name, node);
    return node;
  }

  /** Interned node for calldata bytes [start, start + len). */
  private calldataNode(start: number, len: number): number {
    const key = start * 0x10000 + len;
    const known = this.cdWords.get(key);
    if (known !== undefined) return known;
    const node = this.graph.addNode(Kind.Calldata, 0, 1, this.graph.steps - 1, this.calldataRoots.length);
    this.calldataRoots.push({ start, len });
    this.cdWords.set(key, node);
    return node;
  }

  /** Resolve shadow bytes to runs, then attach the input-dependent ones to a node. */
  private runs(shadow: Shadow, off: number, len: number, word: boolean): Array<[number, number]> {
    const out: Array<[number, number]> = [];
    const end = Math.min(off + len, shadow.length);
    const { tainted } = this.graph;
    for (let i = off; i < end;) {
      const node = shadow.node[i] as number;
      const src = shadow.off[i] as number;
      let j = i + 1;
      while (j < end && shadow.node[j] === node && shadow.off[j] === src + (j - i)) j++;
      if (node === CALLDATA_NODE) out.push([this.calldataNode(src, j - i), packRun(0, word ? i - off : 0, j - i)]);
      else if (tainted[node] === 1) out.push([node, packRun(src & 31, word ? i - off : 0, j - i)]);
      i = j;
    }
    return out;
  }

  /** Attach shadow runs to the newest node. Calldata nodes must exist first, so resolve before adding. */
  private addRuns(shadow: Shadow, off: number, len: number, word: boolean): void {
    const g = this.graph;
    const node = g.count - 1;
    const saved = [g.kind[node], g.op[node], g.step[node], g.aux[node]] as [number, number, number, number];
    g.count--;
    const runs = this.runs(shadow, off, len, word);
    g.addNode(saved[0], saved[1], 0, saved[2], saved[3]);
    for (const [n, meta] of runs) g.addDep(n, meta);
  }

  private steer(node: number): void { if (this.graph.tainted[node] === 1) this.steering.push(node); }

  private push(f: LiveFrame, step: number, node: number, fresh: boolean): void {
    f.stack[f.sp++] = node;
    this.graph.stepNode[step] = node;
    if (fresh) f.result = node;
  }

  /** Load bytes as a word: reuse the stored node when it is exactly one intact word. */
  private load(f: LiveFrame, step: number, op: number, shadow: Shadow, off: number, address: number): void {
    const g = this.graph;
    if (g.tainted[address] === 0) {
      const first = shadow.length >= off + 32 ? (shadow.node[off] as number) : NO_NODE;
      if (first > CODE_NODE && shadow.off[off] === 0) {
        let i = 1;
        while (i < 32 && shadow.node[off + i] === first && shadow.off[off + i] === i) i++;
        // Opaque return buffers and external code have provenance but no captured word.
        if (i === 32 && g.kind[first] !== Kind.Calldata && g.kind[first] !== Kind.Env &&
            !(g.kind[first] === Kind.Op && g.aux[first] === -1)) return this.push(f, step, first, false);
      }
    }
    const runs = this.runs(shadow, off, 32, true);
    const node = g.addNode(Kind.Load, op, 0, step, 0);
    for (const [n, meta] of runs) g.addDep(n, meta);
    if (g.tainted[address] === 1) g.addDep(address, ADDRESS_DEP);
    this.push(f, step, node, true);
  }

  // ---- opcodes -----------------------------------------------------------------------------

  private apply(f: LiveFrame, op: number, step: number): void {
    const g = this.graph;
    const { stack } = f;
    const top = f.sp;
    const arg = (i: number): number => stack[top - 1 - i] as number;
    if (op >= 0x80 && op <= 0x8f) {
      const from = top - (op - 0x7f);
      if (from >= 0) { stack[f.sp++] = stack[from] as number; g.stepNode[step] = stack[from] as number; }
      return;
    }
    if (op >= 0x90 && op <= 0x9f) {
      const other = top - 1 - (op - 0x8f);
      if (other >= 0) { const t = stack[top - 1] as number; stack[top - 1] = stack[other] as number; stack[other] = t; }
      return;
    }
    f.sp -= POPS[op] as number;
    if (op >= 0x5f && op <= 0x7f) return this.push(f, step, g.addNode(Kind.Const, op, 0, step, 0), true);
    if (op >= 0x01 && op <= 0x1e) {
      const n = POPS[op] as number;
      const node = g.addNode(Kind.Op, op, 0, step, 0);
      let tainted = false;
      for (let i = 0; i < n; i++) if (g.tainted[arg(i)] === 1) tainted = true;
      if (tainted) for (let i = 0; i < n; i++) g.addDep(arg(i), 0);
      return this.push(f, step, node, true);
    }
    const range = (offset: number, len: number): boolean => len > 0 && offset < HUGE && len < HUGE;
    switch (op) {
      case 0x50: case 0x5b: case 0x00: case 0xfe: return;
      case 0x51: {
        this.steer(arg(0));
        const off = this.num(0);
        if (off >= HUGE) return this.push(f, step, g.addNode(Kind.Const, op, 0, step, 0), true);
        return this.load(f, step, op, f.memory, off, arg(0));
      }
      case 0x52: case 0x53: {
        this.steer(arg(0));
        if (this.num(0) >= HUGE) return;
        return op === 0x52 ? f.memory.fill(this.num(0), 32, arg(1), 0) : f.memory.fill(this.num(0), 1, arg(1), 31);
      }
      case 0x5e:
        for (let i = 0; i < 3; i++) this.steer(arg(i));
        if (range(Math.max(this.num(0), this.num(1)), this.num(2))) {
          f.memory.copy(this.num(0), f.memory.slice(this.num(1), this.num(2)), 0, this.num(2));
        }
        return;
      case 0x35: {
        this.steer(arg(0));
        const off = this.num(0);
        if (f.calldata) return this.load(f, step, op, f.calldata, off, arg(0));
        const len = Math.max(0, Math.min(32, this.calldataLen - off));
        const root = len > 0 ? this.calldataNode(off, len) : NO_NODE;
        const node = g.addNode(Kind.Load, op, 0, step, 0);
        if (root !== NO_NODE) g.addDep(root, packRun(0, 0, len));
        if (g.tainted[arg(0)] === 1) g.addDep(arg(0), ADDRESS_DEP);
        return this.push(f, step, node, true);
      }
      case 0x37: case 0x39: case 0x3e: case 0x3c: return this.copyIn(f, op, op === 0x3c ? 1 : 0, arg);
      case 0x20: {
        const [off, len] = [this.num(0), this.num(1)];
        this.steer(arg(0));
        this.steer(arg(1));
        const node = g.addNode(Kind.Op, op, 0, step, 0);
        if (!range(off, len)) return this.push(f, step, node, true);
        this.addRuns(f.memory, off, len, false);
        const hash = g.count - 1;
        if (len <= 96) this.preimages.set(hash, this.memoryBytes(f, off, len));
        return this.push(f, step, hash, true);
      }
      case 0x54: case 0x5c: return this.loadStorage(f, op, step, arg(0));
      case 0x55: case 0x5d: {
        this.steer(arg(0));
        const key = this.storageKey(f, op === 0x5d);
        this.journal.push([key, this.storage.get(key)]);
        this.storage.set(key, arg(1));
        g.stepNode[step] = arg(1);
        this.writes.push({ step, key, node: arg(1) });
        return;
      }
      case 0x56: case 0x57: return this.branch(f, op, step, arg);
      case 0xf3: case 0xfd:
        this.steer(arg(0));
        this.steer(arg(1));
        if (range(this.num(0), this.num(1))) f.output = f.memory.slice(this.num(0), this.num(1));
        return;
      case 0xf0: case 0xf5: case 0xf1: case 0xf2: case 0xf4: case 0xfa: return this.beginCall(f, op, step, arg);
      default: return this.environment(f, op, step, arg);
    }
  }

  private memoryBytes(f: LiveFrame, off: number, len: number): Uint8Array {
    const base = this.u32[(f.fp + this.layout.memPtr) >> 2] as number;
    const size = this.u32[(f.fp + this.layout.memLen) >> 2] as number;
    const out = new Uint8Array(len);
    if (off < size) out.set(this.u8.subarray(base + off, base + Math.min(off + len, size)));
    return out;
  }

  private storageKey(f: LiveFrame, transient: boolean): string {
    const key = `${f.info.address}|${this.hexOperand(0)}`;
    if (transient) return `t:${key}`;
    this.touched.slots.add(key);
    return key;
  }

  private addressOperand(depth: number): string { return `0x${this.hexOperand(depth).slice(26)}`; }

  private loadStorage(f: LiveFrame, op: number, step: number, slotNode: number): void {
    this.steer(slotNode);
    const g = this.graph;
    const key = this.storageKey(f, op === 0x5c);
    let source = this.storage.get(key);
    if (source === undefined) {
      if (op === 0x5c) source = ZERO_NODE;
      else {
        source = g.addNode(Kind.Storage, op, 1, step, this.storageRoots.length);
        this.storageRoots.push({ address: f.info.address, slot: this.hexOperand(0), slotNode, transient: false });
      }
      this.storage.set(key, source);
      this.journal.push([key, source]);
    }
    const node = g.addNode(Kind.Load, op, 0, step, 0);
    if (g.tainted[source] === 1) g.addDep(source, packRun(0, 0, 32));
    if (g.tainted[slotNode] === 1) g.addDep(slotNode, ADDRESS_DEP);
    this.push(f, step, node, true);
  }

  private branch(f: LiveFrame, op: number, step: number, arg: (i: number) => number): void {
    const g = this.graph;
    const cond = op === 0x57 ? arg(1) : arg(0);
    if (g.tainted[cond] === 0 && g.tainted[arg(0)] === 0) return;
    const node = g.addNode(Kind.Branch, op, 1, step, f.info.lastBranch);
    if (g.tainted[cond] === 1) g.addDep(cond, 0);
    if (op === 0x57 && g.tainted[arg(0)] === 1) g.addDep(arg(0), ADDRESS_DEP);
    g.value[node * 8] = op === 0x57 && this.hexOperand(1) !== `0x${"0".repeat(64)}` ? 1 : 0;
    g.stepNode[step] = node;
    f.info.lastBranch = node;
    this.steering.push(node);
  }

  /** CALLDATACOPY, CODECOPY, RETURNDATACOPY, EXTCODECOPY. */
  private copyIn(f: LiveFrame, op: number, base: number, arg: (i: number) => number): void {
    for (let i = 0; i < base + 3; i++) this.steer(arg(i));
    const [dst, src, len] = [this.num(base), this.num(base + 1), this.num(base + 2)];
    if (len === 0 || dst >= HUGE || len >= HUGE) return;
    if (op === 0x3e) return f.memory.copy(dst, f.returned, src, len);
    if (op === 0x3c) return f.memory.fill(dst, len, this.envNode(`code:${this.touchCode()}`), 0);
    if (op === 0x39) return f.initcode ? f.memory.copy(dst, f.initcode, src, len) : f.memory.fill(dst, len, CODE_NODE, 0);
    if (f.calldata) return f.memory.copy(dst, f.calldata, src, len);
    const have = Math.max(0, Math.min(len, this.calldataLen - src));
    f.memory.fill(dst, have, CALLDATA_NODE, src);
    f.memory.fill(dst + have, len - have, ZERO_NODE, 0);
  }

  private touchCode(): string {
    const address = this.addressOperand(0);
    this.touched.code.add(address);
    return address;
  }

  private beginCall(f: LiveFrame, op: number, step: number, arg: (i: number) => number): void {
    const create = op === 0xf0 || op === 0xf5;
    const hasValue = op === 0xf1 || op === 0xf2;
    const at = create ? 1 : hasValue ? 3 : 2;
    const pops = POPS[op] as number;
    for (let i = create ? 0 : 1; i < pops; i++) this.steer(arg(i));
    const [inOff, inLen] = [this.num(at), this.num(at + 1)];
    f.call = {
      op, step, input: inLen > 0 && inLen < HUGE && inOff < HUGE ? f.memory.slice(inOff, inLen) : new Shadow(1),
      outOff: create ? 0 : this.num(at + 2), outLen: create ? 0 : this.num(at + 3), inputLen: arg(at + 1),
      to: create ? ZERO_NODE : arg(1), value: create ? arg(0) : hasValue ? arg(2) : ZERO_NODE,
    };
    this.childOf = null;
    if (!create) this.touched.code.add(this.addressOperand(1));
    if (create || (hasValue && this.num(2) !== 0)) {
      this.touched.balances.add(f.info.address);
      if (!create) this.touched.balances.add(this.addressOperand(1));
    }
    f.stack[f.sp++] = ZERO_NODE;
  }

  private environment(f: LiveFrame, op: number, step: number, arg: (i: number) => number): void {
    const g = this.graph;
    if (op >= 0xa0 && op <= 0xa4) {
      this.steer(arg(0));
      this.steer(arg(1));
      return;
    }
    if (PUSHES[op] === 0) return;
    const nested = f.calldata !== null;
    const own = op === 0x33 ? f.caller : op === 0x34 ? f.value : op === 0x36 && nested ? f.lenNode : NO_NODE;
    const fixed = op === 0x30 || op === 0x38 || op === 0x3d || op === 0x58 || op === 0x59 || (op === 0x36 && f.initcode !== null);
    if (own > ZERO_NODE && !fixed) return this.push(f, step, own, true);
    if (fixed || own === ZERO_NODE) return this.push(f, step, g.addNode(Kind.Const, op, 0, step, 0), true);
    if (op === 0x3b || op === 0x3f) this.touchCode();
    if (op === 0x31 || op === 0x47) this.touched.balances.add(op === 0x47 ? f.info.address : this.addressOperand(0));
    const name = envName(op, op === 0x47 ? f.info.address : POPS[op] === 1 ? this.addressOperand(0) : "");
    const root = this.envNode(name);
    const node = g.addNode(Kind.Load, op, 0, step, 0);
    g.addDep(root, packRun(0, 0, 32));
    if (POPS[op] === 1 && g.tainted[arg(0)] === 1) g.addDep(arg(0), ADDRESS_DEP);
    this.push(f, step, node, true);
  }
}

function envName(op: number, subject: string): string {
  if (op === 0x31 || op === 0x47) return `balance:${subject}`;
  if (op === 0x3b || op === 0x3f) return `code:${subject}`;
  const plain: Record<number, string> = {
    0x32: "origin", 0x36: "calldatasize", 0x3a: "gasPrice", 0x41: "coinbase", 0x42: "timestamp", 0x43: "blockNumber",
    0x44: "prevRandao", 0x45: "blockGasLimit", 0x46: "chainId", 0x48: "baseFee", 0x4a: "blobBaseFee", 0x5a: "gas",
  };
  return plain[op] ?? `${(NAMES[op] as string).toLowerCase()}:${subject}`;
}
