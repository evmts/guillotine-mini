/**
 * Backward slicing with byte-level demand.
 *
 * Demand starts as a set of bytes of one value and flows to the inputs. Masks, shifts and packed
 * storage narrow it, so a slice names the bytes that matter instead of the whole word.
 */
import { ADDRESS_DEP, type Graph, Kind, isRun, runDst, runLen, runSrc } from "./graph.ts";
import type { Recorder } from "./recorder.ts";

/** Bit i set means byte i is demanded; byte 0 is the most significant. */
export type ByteMask = number;
export const ALL: ByteMask = 0xffff_ffff;

export type InputRoot =
  | { readonly kind: "calldata"; readonly start: number; readonly len: number }
  | { readonly kind: "storage"; readonly address: string; readonly slot: string; readonly byte: number; readonly len: number; readonly slotNode: number }
  | { readonly kind: "env"; readonly name: string };

export interface Slice {
  readonly nodes: number[];
  readonly roots: InputRoot[];
}

const span = (from: number, len: number): ByteMask => {
  const to = Math.min(32, from + len);
  let m = 0;
  for (let i = Math.max(0, from); i < to; i++) m |= 1 << i;
  return m >>> 0;
};
/** Bytes that a carry can reach: everything at or below the most significant demanded byte. */
const carry = (mask: ByteMask): ByteMask => span(31 - Math.clz32(mask & -mask), 32);

function bytesEqual(g: Graph, node: number, byte: number): ByteMask {
  let m = 0;
  for (let i = 0; i < 32; i++) if (g.byte(node, i) === byte) m |= 1 << i;
  return m >>> 0;
}

/** Demand on the value operand of a shift by a known amount. */
function shifted(op: number, bits: bigint, mask: ByteMask): ByteMask {
  if (bits >= 256n) return op === 0x1d ? 1 : 0;
  const whole = Number(bits) >> 3;
  const spill = (Number(bits) & 7) !== 0;
  let m = 0;
  for (let i = 0; i < 32; i++) {
    if (((mask >>> i) & 1) === 0) continue;
    const from = op === 0x1b ? i + whole : i - whole;
    const next = op === 0x1b ? from + 1 : from - 1;
    if (from >= 0 && from < 32) m |= 1 << from;
    if (spill && next >= 0 && next < 32) m |= 1 << next;
    if (op === 0x1d && (from < 0 || next < 0)) m |= 1;
  }
  return m >>> 0;
}

/** log2 of a power of two, or -1. Compilers unpack fields with DIV and MUL as well as shifts. */
function log2(v: bigint): bigint {
  return v > 0n && (v & (v - 1n)) === 0n ? BigInt(v.toString(2).length - 1) : -1n;
}

/** Demand that `mask` on an opcode result places on operand `i`. */
function operandDemand(g: Graph, node: number, first: number, i: number, mask: ByteMask): ByteMask {
  const op = g.op[node] as number;
  const other = g.depNode[first + (1 - i)] as number;
  const self = g.depNode[first + i] as number;
  switch (op) {
    case 0x01: case 0x03: return carry(mask);
    case 0x02: {
      if (g.big(other) === 0n && (i === 1 || g.big(self) !== 0n)) return 0;
      const bits = g.tainted[other] === 1 ? -1n : log2(g.big(other));
      return bits >= 0n ? shifted(0x1b, bits, mask) : carry(mask);
    }
    case 0x04: case 0x06: {
      const bits = i === 0 ? log2(g.big(other)) : -1n;
      if (bits < 0n) return ALL;
      return op === 0x04 ? shifted(0x1c, bits, mask) : (mask & span(31 - Number((bits + 7n) >> 3n) + 1, 32)) >>> 0;
    }
    case 0x10: case 0x11: case 0x12: case 0x13: case 0x14: case 0x15: return (mask >>> 31) === 1 ? ALL : 0;
    case 0x16: case 0x17: {
      // An absorbing byte in one operand hides the other. When both absorb, a constant explains it, else operand 0.
      const absorbing = op === 0x16 ? 0 : 0xff;
      const hidden = bytesEqual(g, other, absorbing);
      const shared = i === 0 && g.tainted[other] === 1 ? bytesEqual(g, self, absorbing) : 0;
      const keep = hidden & ~shared;
      return (mask & ~keep) >>> 0;
    }
    case 0x18: case 0x19: return mask;
    case 0x1a: return i === 0 ? ALL : g.big(other) < 32n ? span(Number(g.big(other)), 1) : 0;
    case 0x1b: case 0x1c: case 0x1d: return i === 0 ? ALL : shifted(op, g.big(other), mask);
    case 0x0b: {
      if (i === 0) return ALL;
      const sign = g.big(other) < 31n ? 31 - Number(g.big(other)) : 0;
      return (((mask & span(sign, 32)) | (mask & span(0, sign) ? 1 << sign : 0)) >>> 0);
    }
    default: return ALL;
  }
}

function runDemand(kind: number, meta: number, mask: ByteMask): ByteMask {
  const [src, dst, len] = [runSrc(meta), runDst(meta), runLen(meta)];
  if (kind !== Kind.Load || len > 32) return len > 32 ? ALL : span(src, len);
  let m = 0;
  for (let i = 0; i < len; i++) if ((mask >>> (dst + i)) & 1) m |= 1 << (src + i);
  return m >>> 0;
}

export interface SliceOptions {
  /** Also follow the values that chose an address, storage slot or call target. Default true. */
  readonly addresses?: boolean;
  /** Also follow everything that steered control flow and effects. Default false. */
  readonly steering?: boolean;
}

export function sliceFrom(rec: Recorder, targets: ReadonlyArray<readonly [number, ByteMask]>, options: SliceOptions = {}): Slice {
  const g = rec.graph;
  const demand = new Uint32Array(g.count);
  let start = -1;
  const want = (node: number, mask: ByteMask): void => {
    if (mask === 0 || g.tainted[node] === 0) return;
    demand[node] = ((demand[node] as number) | mask) >>> 0;
    if (node > start) start = node;
  };
  for (const [node, mask] of targets) want(node, mask);
  if (options.steering) for (const node of rec.steering) want(node, ALL);
  const nodes: number[] = [];
  const roots: InputRoot[] = [];
  for (let id = start; id > 0; id--) {
    const mask = demand[id] as number;
    if (mask === 0) continue;
    nodes.push(id);
    const kind = g.kind[id] as number;
    if (kind === Kind.Calldata || kind === Kind.Storage || kind === Kind.Env) {
      collectRoot(rec, id, kind, mask, roots);
      continue;
    }
    const first = g.depStart[id] as number;
    const end = g.depStart[id + 1] as number;
    for (let d = first; d < end; d++) {
      const meta = g.depMeta[d] as number;
      const dep = g.depNode[d] as number;
      if (meta & ADDRESS_DEP) { if (options.addresses !== false) want(dep, ALL); }
      else if (isRun(meta)) want(dep, runDemand(kind, meta, mask));
      else want(dep, kind === Kind.Op ? operandDemand(g, id, first, d - first, mask) : ALL);
    }
  }
  return { nodes, roots: mergeRoots(roots) };
}

function collectRoot(rec: Recorder, id: number, kind: number, mask: ByteMask, out: InputRoot[]): void {
  const aux = rec.graph.aux[id] as number;
  if (kind === Kind.Env) {
    out.push({ kind: "env", name: rec.envNames[aux] as string });
    return;
  }
  const calldata = kind === Kind.Calldata ? rec.calldataRoots[aux] : undefined;
  if (calldata && calldata.len > 32) {
    out.push({ kind: "calldata", start: calldata.start, len: calldata.len });
    return;
  }
  for (let i = 0; i < 32; i++) {
    if (((mask >>> i) & 1) === 0) continue;
    let j = i;
    while (j < 32 && (mask >>> j) & 1) j++;
    if (calldata) out.push({ kind: "calldata", start: calldata.start + i, len: Math.min(j, calldata.len) - i });
    else {
      const s = rec.storageRoots[aux];
      if (s) out.push({ kind: "storage", address: s.address, slot: s.slot, byte: i, len: j - i, slotNode: s.slotNode });
    }
    i = j;
  }
}

/** Drop duplicates and calldata ranges contained in larger ones. */
function mergeRoots(roots: InputRoot[]): InputRoot[] {
  const seen = new Map<string, InputRoot>();
  for (const r of roots) seen.set(rootKey(r), r);
  const list = [...seen.values()].filter((r) => !(r.kind === "calldata" && r.len <= 0));
  return list.filter((r) => r.kind !== "calldata" || !list.some((o) =>
    o !== r && o.kind === "calldata" && o.start <= r.start && o.start + o.len >= r.start + r.len && o.len > r.len));
}

export function rootKey(r: InputRoot): string {
  if (r.kind === "calldata") return `calldata[${r.start}:${r.start + r.len}]`;
  if (r.kind === "storage") return `storage ${r.address} ${r.slot} [${r.byte}:${r.byte + r.len}]`;
  return `env ${r.name}`;
}
