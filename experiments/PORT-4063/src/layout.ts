/**
 * Runtime calibration of the interpreter frame.
 *
 * The published WASM calls `js_opcode_callback(opcode, framePtr)` before every opcode but the
 * frame layout is not part of the ABI. We run one known program and locate each field by its
 * known contents. A field that is missing or ambiguous is an error, never a guess.
 */
export interface FrameLayout {
  readonly stackPtr: number;
  readonly stackLen: number;
  readonly memPtr: number;
  readonly memLen: number;
  readonly pc: number;
  readonly gas: number;
  readonly address: number;
  readonly codeAddress: number;
  readonly returnPtr: number;
  readonly returnLen: number;
}

const SPAN = 480;
const SENTINEL = "112233445566778899aabbccddeeff0123456789abcdef0fedcba98765432100";
const hexByte = (b: number): string => b.toString(16).padStart(2, "0");

export const PROBE = {
  caller: `0x${"a1".repeat(20)}`,
  target: `0x${"b2".repeat(20)}`,
  library: `0x${"c3".repeat(20)}`,
  gas: 1_000_000n,
  /** Store a sentinel, DELEGATECALL the library, observe its return data. */
  targetCode: `0x7f${SENTINEL}602052${"5f".repeat(4)}73${"c3".repeat(20)}62010000f45800`,
  /** Return 64 bytes beginning with the sentinel. */
  libraryCode: `0x7f${SENTINEL}5f5260405ff3`,
} as const;

interface Shot {
  readonly fp: number;
  readonly frame: Uint8Array;
  readonly sentinelAt: ReadonlyMap<number, "le" | "be">;
}

export class LayoutProbe {
  private readonly shots: Shot[] = [];

  /** Call from the opcode callback while the probe program runs. */
  observe(memory: Uint8Array, fp: number): void {
    const frame = memory.slice(fp, fp + SPAN);
    const view = new DataView(frame.buffer);
    const sentinelAt = new Map<number, "le" | "be">();
    for (let o = 0; o + 4 <= SPAN; o += 4) {
      const ptr = view.getUint32(o, true);
      if (ptr === 0 || ptr + 64 > memory.length) continue;
      const word = Array.from(memory.subarray(ptr, ptr + 32), hexByte);
      const next = Array.from(memory.subarray(ptr + 32, ptr + 64), hexByte).join("");
      if (word.slice().reverse().join("") === SENTINEL) sentinelAt.set(o, "le");
      else if (word.join("") === SENTINEL || next === SENTINEL) sentinelAt.set(o, "be");
    }
    this.shots.push({ fp, frame, sentinelAt });
  }

  solve(): FrameLayout {
    const root = this.shots[0];
    if (!root) throw new Error("calibration: the opcode callback never fired");
    const parent = this.shots.filter((s) => s.fp === root.fp);
    const child = this.shots.filter((s) => s.fp !== root.fp);
    // PUSH32 PUSH1 MSTORE 4*PUSH0 PUSH20 PUSH3 DELEGATECALL PC STOP | PUSH32 PUSH0 MSTORE PUSH1 PUSH0 RETURN
    if (parent.length !== 12 || child.length !== 6) {
      throw new Error(`calibration: expected 12+6 steps, saw ${parent.length}+${child.length}`);
    }
    const u32 = (s: Shot, o: number): number => new DataView(s.frame.buffer).getUint32(o, true);
    const i64 = (s: Shot, o: number): bigint => new DataView(s.frame.buffer).getBigInt64(o, true);
    const at = (list: Shot[], i: number): Shot => list[i] as Shot;
    const pcs = [0, 33, 35, 36, 37, 38, 39, 40, 61, 65, 66, 67];
    const gases = [0, 3, 6, 15].map((g) => PROBE.gas - BigInt(g));

    const stackPtr = unique("stack", 4, (o) =>
      at(parent, 1).sentinelAt.get(o) === "le" && u32(at(parent, 0), o + 4) === 0 &&
      u32(at(parent, 1), o + 4) === 1 && u32(at(parent, 2), o + 4) === 2 && u32(at(parent, 9), o + 4) === 6);
    const memPtr = unique("memory", 4, (o) =>
      at(parent, 3).sentinelAt.get(o) === "be" && !at(parent, 2).sentinelAt.has(o) && u32(at(parent, 3), o + 4) === 64);
    const returnPtr = unique("return data", 4, (o) =>
      at(parent, 10).sentinelAt.get(o) === "be" && !at(parent, 9).sentinelAt.has(o) && u32(at(parent, 10), o + 4) === 64);
    const holds = (s: Shot, o: number, byte: number): boolean =>
      s.frame.subarray(o, o + 20).every((b) => b === byte) && o + 20 <= SPAN;
    return {
      stackPtr, stackLen: stackPtr + 4, memPtr, memLen: memPtr + 4, returnPtr, returnLen: returnPtr + 4,
      pc: unique("pc", 4, (o) => pcs.every((pc, i) => u32(at(parent, i), o) === pc)),
      gas: unique("gas", 8, (o) => gases.every((g, i) => i64(at(parent, i), o) === g)),
      address: unique("address", 1, (o) => holds(root, o, 0xb2) && holds(at(child, 0), o, 0xb2)),
      codeAddress: unique("code address", 1, (o) => holds(root, o, 0xb2) && holds(at(child, 0), o, 0xc3)),
    };
  }
}

function unique(name: string, step: number, test: (offset: number) => boolean): number {
  const hits: number[] = [];
  for (let o = 0; o + 8 <= SPAN; o += step) if (test(o)) hits.push(o);
  if (hits.length !== 1) throw new Error(`calibration: ${hits.length} candidates for ${name}`);
  return hits[0] as number;
}
