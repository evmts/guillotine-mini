/** Columnar storage for the dynamic dependence graph. Node ids are topologically ordered. */
export const Kind = {
  Const: 0, Op: 1, Calldata: 2, Storage: 3, Env: 4, Branch: 5, CallResult: 6, Load: 7,
} as const;

/** Dependency metadata: 0 is a positional operand. Otherwise a byte run and/or address flag. */
export const ADDRESS_DEP = 0x8000_0000;
const RUN = 0x4000_0000;
export const packRun = (src: number, dst: number, len: number): number =>
  (RUN | (Math.min(len, 0x3fff) << 12) | (dst << 6) | src) >>> 0;
export const isRun = (meta: number): boolean => (meta & RUN) !== 0;
export const runSrc = (meta: number): number => meta & 63;
export const runDst = (meta: number): number => (meta >>> 6) & 63;
export const runLen = (meta: number): number => (meta >>> 12) & 0x3fff;

export const NO_NODE = -1;
export const ZERO_NODE = 0;

function grow<T extends Int32Array | Uint32Array | Uint8Array | Float64Array>(old: T, make: (n: number) => T, min: number): T {
  const next = make(Math.max(old.length * 2, min));
  next.set(old);
  return next;
}
const i32 = (n: number): Int32Array => new Int32Array(n);
const u32 = (n: number): Uint32Array => new Uint32Array(n);
const u8 = (n: number): Uint8Array => new Uint8Array(n);
const f64 = (n: number): Float64Array => new Float64Array(n);

export class Graph {
  count = 0;
  depCount = 0;
  steps = 0;
  kind = u8(1 << 14);
  op = u8(1 << 14);
  /** 1 when any transaction input can influence the value. */
  tainted = u8(1 << 14);
  step = i32(1 << 14);
  aux = i32(1 << 14);
  depStart = i32((1 << 14) + 1);
  /** 256-bit values, eight little-endian limbs per node. */
  value = u32(8 << 14);
  depNode = i32(1 << 15);
  depMeta = u32(1 << 15);

  stepOp = u8(1 << 16);
  stepPc = u32(1 << 16);
  stepFrame = i32(1 << 16);
  stepNode = i32(1 << 16);
  stepGas = f64(1 << 16);

  addNode(kind: number, op: number, tainted: number, step: number, aux: number): number {
    const id = this.count++;
    if (id >= this.kind.length) this.growNodes();
    this.kind[id] = kind;
    this.op[id] = op;
    this.tainted[id] = tainted;
    this.step[id] = step;
    this.aux[id] = aux;
    this.depStart[id] = this.depCount;
    this.depStart[id + 1] = this.depCount;
    return id;
  }

  /** Append a dependency to the newest node. */
  addDep(node: number, meta: number): void {
    const at = this.depCount++;
    if (at >= this.depNode.length) {
      this.depNode = grow(this.depNode, i32, 0);
      this.depMeta = grow(this.depMeta, u32, 0);
    }
    this.depNode[at] = node;
    this.depMeta[at] = meta;
    this.depStart[this.count] = this.depCount;
    if (this.tainted[node] === 1) this.tainted[this.count - 1] = 1;
  }

  addStep(op: number, pc: number, frame: number, gas: number): number {
    const at = this.steps++;
    if (at >= this.stepOp.length) {
      this.stepOp = grow(this.stepOp, u8, 0);
      this.stepPc = grow(this.stepPc, u32, 0);
      this.stepFrame = grow(this.stepFrame, i32, 0);
      this.stepNode = grow(this.stepNode, i32, 0);
      this.stepGas = grow(this.stepGas, f64, 0);
    }
    this.stepOp[at] = op;
    this.stepPc[at] = pc;
    this.stepFrame[at] = frame;
    this.stepGas[at] = gas;
    this.stepNode[at] = NO_NODE;
    return at;
  }

  private growNodes(): void {
    this.kind = grow(this.kind, u8, 0);
    this.op = grow(this.op, u8, 0);
    this.tainted = grow(this.tainted, u8, 0);
    this.step = grow(this.step, i32, 0);
    this.aux = grow(this.aux, i32, 0);
    this.depStart = grow(this.depStart, i32, this.kind.length + 1);
    this.value = grow(this.value, u32, 0);
  }

  /** Byte `i` of a value, where byte 0 is the most significant. */
  byte(node: number, i: number): number {
    const le = 31 - i;
    return ((this.value[node * 8 + (le >> 2)] as number) >>> ((le & 3) * 8)) & 255;
  }

  big(node: number): bigint {
    let v = 0n;
    for (let i = 7; i >= 0; i--) v = (v << 32n) | BigInt(this.value[node * 8 + i] as number);
    return v;
  }

  setBig(node: number, v: bigint): void {
    for (let i = 0; i < 8; i++) this.value[node * 8 + i] = Number((v >> BigInt(i * 32)) & 0xffff_ffffn);
  }

  /** Bytes held by the graph's backing arrays. */
  bytes(): number {
    return [this.kind, this.op, this.tainted, this.step, this.aux, this.depStart, this.value, this.depNode,
      this.depMeta, this.stepOp, this.stepPc, this.stepFrame, this.stepNode, this.stepGas]
      .reduce((n, a) => n + a.byteLength, 0);
  }
}

/** Per-byte shadow: which node wrote each byte, and which byte of that node it is. */
export class Shadow {
  node: Int32Array;
  off: Uint32Array;
  length = 0;

  constructor(capacity = 256) {
    this.node = i32(capacity);
    this.off = u32(capacity);
  }

  private reserve(end: number): void {
    if (end > this.node.length) {
      this.node = grow(this.node, i32, end);
      this.off = grow(this.off, u32, end);
    }
    if (end > this.length) this.length = end;
  }

  fill(at: number, len: number, node: number, offset: number): void {
    if (len === 0) return;
    this.reserve(at + len);
    const { node: n, off: o } = this;
    for (let i = 0; i < len; i++) {
      n[at + i] = node;
      o[at + i] = offset + i;
    }
  }

  /** Copy with EVM zero-extension past the end of the source. */
  copy(at: number, from: Shadow, src: number, len: number): void {
    if (len === 0) return;
    this.reserve(at + len);
    const have = Math.max(0, Math.min(len, from.length - src));
    if (have > 0) {
      const srcNode = from.node.subarray(src, src + have);
      const srcOff = from.off.subarray(src, src + have);
      this.node.set(srcNode, at);
      this.off.set(srcOff, at);
    }
    this.node.fill(ZERO_NODE, at + have, at + len);
  }

  slice(src: number, len: number): Shadow {
    const out = new Shadow(Math.max(len, 1));
    out.copy(0, this, src, len);
    out.length = len;
    return out;
  }
}
