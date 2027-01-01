/** Turns a recording into answers: which check failed, which inputs decided it, what would flip it. */
import { type Engine, type Outcome, type Recording, type Scenario, readRoot, rootBytes, writeRoot } from "./host.ts";
import { Kind, NO_NODE } from "./graph.ts";
import { NAMES } from "./opcodes.ts";
import type { FrameInfo, Recorder } from "./recorder.ts";
import { ALL, type InputRoot, type Slice, rootKey, sliceFrom } from "./slice.ts";

export interface Failure {
  readonly frame: FrameInfo;
  /** The opcode that ended the failing frame. */
  readonly haltStep: number;
  readonly halt: "revert" | "invalid" | "exceptional";
  /** Input-dependent branches before the halt, nearest first. */
  readonly guards: number[];
}
export interface Comparison { readonly op: string; readonly left: bigint; readonly right: bigint; readonly leftRoots: InputRoot[]; readonly rightRoots: InputRoot[] }
export interface Flip {
  readonly root: InputRoot;
  readonly from: bigint;
  /** The adjacent value, one closer to `from`, was also run and does not have this effect. */
  readonly to: bigint;
  /** "succeeds": the transaction completes. "advances": this check passes and a later one fails. */
  readonly effect: "succeeds" | "advances";
  readonly scenario: Scenario;
}
export interface Explanation {
  readonly failure: Failure;
  readonly guard: number;
  readonly comparison: Comparison | null;
  readonly slice: Slice;
  readonly flips: Flip[];
  readonly runs: number;
}

/** Follow failed calls down to the frame where the failure began. */
export function findFailure(rec: Recorder): Failure | null {
  const g = rec.graph;
  let frame = rec.frames[0];
  if (!frame || frame.ok) return null;
  for (;;) {
    const current: FrameInfo = frame;
    const guards = branchesOf(rec, current);
    const child = guards.length > 0 ? failedCall(rec, guards[0] as number) : null;
    const op = g.stepOp[current.lastStep] as number;
    if (!child || (op !== 0xfd && op !== 0xfe)) {
      return { frame: current, haltStep: current.lastStep, halt: op === 0xfd ? "revert" : op === 0xfe ? "invalid" : "exceptional", guards };
    }
    frame = child;
  }
}

function branchesOf(rec: Recorder, frame: FrameInfo): number[] {
  const out: number[] = [];
  for (let b = frame.lastBranch; b !== NO_NODE; b = rec.graph.aux[b] as number) out.push(b);
  return out;
}

/** The failed call whose success flag this branch tested, if any. */
function failedCall(rec: Recorder, guard: number): FrameInfo | null {
  const g = rec.graph;
  let node = g.depNode[g.depStart[guard] as number] as number;
  while (g.kind[node] === Kind.Op && g.op[node] === 0x15) node = g.depNode[g.depStart[node] as number] as number;
  if (g.kind[node] !== Kind.CallResult || g.big(node) !== 0n) return null;
  return rec.frames[g.aux[node] as number] ?? null;
}

const COMPARES = new Set([0x03, 0x10, 0x11, 0x12, 0x13, 0x14, 0x18]);

export function comparisonAt(rec: Recorder, guard: number): Comparison | null {
  const g = rec.graph;
  let node = g.depNode[g.depStart[guard] as number] as number;
  while (g.kind[node] === Kind.Op && g.op[node] === 0x15) node = g.depNode[g.depStart[node] as number] as number;
  if (g.kind[node] !== Kind.Op || !COMPARES.has(g.op[node] as number)) return null;
  const first = g.depStart[node] as number;
  const [left, right] = [g.depNode[first] as number, g.depNode[first + 1] as number];
  const direct = (n: number): InputRoot[] => sliceFrom(rec, [[n, ALL]], { addresses: false }).roots;
  return { op: NAMES[g.op[node] as number] as string, left: g.big(left), right: g.big(right), leftRoots: direct(left), rightRoots: direct(right) };
}

/** Identity of a branch across runs: code, pc, and how many times it has been reached. */
function guardKey(rec: Recorder, guard: number): string {
  const g = rec.graph;
  const step = g.step[guard] as number;
  const pc = g.stepPc[step];
  const code = (rec.frames[g.stepFrame[step] as number] as FrameInfo).codeAddress;
  let hits = 0;
  for (let i = 0; i < step; i++) {
    if (g.stepPc[i] === pc && (rec.frames[g.stepFrame[i] as number] as FrameInfo).codeAddress === code) hits++;
  }
  return `${code}:${pc}:${hits}`;
}

export interface ExplainOptions {
  /** Inputs the caller is willing to change. Default: all. */
  readonly allow?: (root: InputRoot) => boolean;
  readonly maxGuards?: number;
  /** Search at most this many inputs, contract state first. The slice still lists every input. */
  readonly maxInputs?: number;
}

const RANK = { storage: 0, env: 1, calldata: 2 } as const;

export function explainFailure(engine: Engine, s: Scenario, recording: Recording, options: ExplainOptions = {}): Explanation | null {
  const rec = recording.recorder;
  const failure = findFailure(rec);
  if (!failure) return null;
  const search = new FlipSearch(engine, s, rec, failure);
  if (failure.halt === "exceptional") {
    const flip = search.flip({ kind: "env", name: "gas" }, null);
    if (flip || failure.guards.length === 0) {
      const roots: InputRoot[] = [{ kind: "env", name: "gas" }];
      return { failure, guard: NO_NODE, comparison: null, slice: { nodes: [], roots }, flips: flip ? [flip] : [], runs: search.runs };
    }
  }
  const allow = options.allow ?? (() => true);
  let best: Explanation | null = null;
  // The nearest branch may only sit before the failing one. Accept a guard once a flip proves it.
  for (const guard of failure.guards.slice(0, options.maxGuards ?? 4)) {
    const slice = sliceFrom(rec, [[guard, ALL]]);
    const comparison = comparisonAt(rec, guard);
    const inputs = slice.roots.filter(allow).sort((a, b) => RANK[a.kind] - RANK[b.kind]).slice(0, options.maxInputs ?? 8);
    const flips = inputs.map((r) => search.flip(r, comparison, guard)).filter((f): f is Flip => f !== null)
      .sort((a, b) => Number(b.effect === "succeeds") - Number(a.effect === "succeeds"));
    const result = { failure, guard, comparison, slice, flips, runs: search.runs };
    if (flips.length > 0) return result;
    best ??= result;
  }
  return best ? { ...best, runs: search.runs } : { failure, guard: NO_NODE, comparison: null, slice: { nodes: [], roots: [] }, flips: [], runs: search.runs };
}

class FlipSearch {
  runs = 0;
  private readonly engine: Engine;
  private readonly s: Scenario;
  private readonly rec: Recorder;
  private readonly failure: Failure;
  private keyOf: Map<number, string> | null = null;

  constructor(engine: Engine, s: Scenario, rec: Recorder, failure: Failure) {
    this.engine = engine;
    this.s = s;
    this.rec = rec;
    this.failure = failure;
  }

  flip(root: InputRoot, c: Comparison | null, guard: number = NO_NODE): Flip | null {
    const from = readRoot(this.s, root);
    const max = (1n << BigInt(8 * rootBytes(root))) - 1n;
    if (from === null || rootBytes(root) > 32) return null;
    const usable = (v: bigint): boolean => v >= 0n && v <= max && v !== from;
    const gas = root.kind === "env" && root.name === "gas";
    const near = thresholds(from, c).filter(usable);
    const far = (gas ? gasLadder(from) : ladder(from, c, max)).filter(usable);
    // A value that completes the transaction beats one that only gets past this check.
    for (const v of new Set([...near, ...far])) {
      if (this.succeeds(root, v)) return this.tighten(root, from, v, "succeeds", guard);
    }
    if (guard === NO_NODE) return null;
    for (const v of new Set(c ? near : [...near, ...far])) if (this.advances(root, v, guard)) return this.tighten(root, from, v, "advances", guard);
    return null;
  }

  private succeeds(root: InputRoot, v: bigint): boolean {
    this.runs++;
    return this.engine.run(writeRoot(this.s, root, v)).success;
  }

  /** True when the run gets past `guard` and then fails somewhere later. */
  private advances(root: InputRoot, v: bigint, guard: number): boolean {
    this.runs++;
    const again = this.engine.record(writeRoot(this.s, root, v)).recorder;
    const failure = findFailure(again);
    if (!failure) return false;
    this.keyOf ??= new Map();
    let key = this.keyOf.get(guard);
    if (key === undefined) this.keyOf.set(guard, key = guardKey(this.rec, guard));
    const { graph } = this.rec;
    if (failure.haltStep <= (graph.step[guard] as number)) return false;
    const samePlace = failure.frame.id === this.failure.frame.id && failure.frame.codeAddress === this.failure.frame.codeAddress &&
      again.graph.stepPc[failure.haltStep] === graph.stepPc[this.failure.haltStep];
    return !(samePlace && failure.guards.slice(0, 4).some((b) => guardKey(again, b) === key));
  }

  /** Bisect towards the original value. Both sides of the reported boundary were executed. */
  private tighten(root: InputRoot, from: bigint, found: bigint, effect: Flip["effect"], guard: number): Flip {
    const works = (v: bigint): boolean => (effect === "succeeds" ? this.succeeds(root, v) : this.advances(root, v, guard));
    const to = bisect(from, found, works);
    return { root, from, to, effect, scenario: writeRoot(this.s, root, to) };
  }
}

/** Smallest change from `bad` that works. Tries the neighbour first because thresholds are usually exact. */
function bisect(bad: bigint, good: bigint, works: (v: bigint) => boolean): bigint {
  const neighbour = good > bad ? good - 1n : good + 1n;
  if (neighbour === bad || !works(neighbour)) return good;
  good = neighbour;
  while (good - bad > 1n || bad - good > 1n) {
    const mid = (good + bad) / 2n;
    if (works(mid)) good = mid;
    else bad = mid;
  }
  return good;
}

/** Values that would make the two sides of the comparison meet. */
function thresholds(from: bigint, c: Comparison | null): bigint[] {
  if (!c) return [];
  const d = c.right - c.left;
  return [from + d, from - d, from + d + 1n, from + d - 1n, from - d - 1n, from - d + 1n, c.left, c.right, from ^ 1n];
}
/** Widening steps from the threshold, then the extremes. */
function ladder(from: bigint, c: Comparison | null, max: bigint): bigint[] {
  const d = c ? (c.right > c.left ? c.right - c.left : c.left - c.right) + 1n : 0n;
  const out: bigint[] = [];
  if (d > 0n) for (let k = 4n; k <= 40n; k += 4n) out.push(from + (d << k), from - (d << k));
  return [...out, max >> 1n, max, 0n, 1n];
}
const gasLadder = (from: bigint): bigint[] => [2n, 4n, 16n, 64n, 256n].map((k) => from * k);

export interface Repair { readonly steps: Explanation[]; readonly edits: Flip[]; readonly fixed: boolean; readonly scenario: Scenario; readonly outcome: Outcome }

/** Explain and flip until the transaction succeeds, then shrink every edit to its minimum. */
export function repair(engine: Engine, s: Scenario, options: ExplainOptions & { readonly maxRounds?: number } = {}): Repair {
  const steps: Explanation[] = [];
  const edits = new Map<string, Flip>();
  const rounds = new Map<string, number>();
  let scenario = s;
  for (let i = 0; i < (options.maxRounds ?? 24); i++) {
    const recording = engine.record(scenario);
    const why = explainFailure(engine, scenario, recording, options);
    if (!why) break;
    steps.push(why);
    const flip = why.flips.find((f) => f.effect === "succeeds") ?? why.flips[0];
    if (!flip) break;
    const key = rootKey(flip.root);
    const round = rounds.get(key) ?? 0;
    rounds.set(key, round + 1);
    // The same input keeps running short: overshoot now, shrink at the end.
    const max = (1n << BigInt(8 * rootBytes(flip.root))) - 1n;
    const far = flip.from + ((flip.to - flip.from) << BigInt(4 * round));
    const to = flip.effect === "succeeds" ? flip.to : far < 0n ? 0n : far > max ? max : far;
    scenario = writeRoot(scenario, flip.root, to);
    edits.set(key, { ...flip, from: edits.get(key)?.from ?? flip.from, to, scenario });
  }
  const outcome = engine.run(scenario);
  if (!outcome.success) return { steps, edits: [...edits.values()], fixed: false, scenario, outcome };
  return shrink(engine, scenario, steps, [...edits.values()]);
}

function shrink(engine: Engine, start: Scenario, steps: Explanation[], edits: Flip[]): Repair {
  let scenario = start;
  const kept: Flip[] = [];
  for (const edit of edits) {
    const works = (v: bigint): boolean => engine.run(writeRoot(scenario, edit.root, v)).success;
    const to = works(edit.from) ? edit.from : bisect(edit.from, edit.to, works);
    scenario = writeRoot(scenario, edit.root, to);
    if (to !== edit.from) kept.push({ ...edit, to, effect: "succeeds", scenario });
  }
  return { steps, edits: kept, fixed: true, scenario, outcome: engine.run(scenario) };
}

/** Where one 32-byte word of the return data came from. */
export function explainOutput(rec: Recorder, word: number, steering = false): Slice {
  const out = rec.output;
  const targets: Array<[number, number]> = [];
  for (let i = word * 32; i < Math.min(out.length, word * 32 + 32); i++) {
    const node = out.node[i] as number;
    const g = rec.graph;
    if (node > 2 || node === 1) targets.push([node, g.kind[node] === Kind.Calldata ? ALL : 1 << ((out.off[i] as number) & 31)]);
  }
  return sliceFrom(rec, targets, { steering });
}

/** Where the final value of a storage slot came from. */
export function explainStorage(rec: Recorder, address: string, slot: string, steering = false): Slice | null {
  const node = rec.storageNode(address, slot);
  return node === undefined ? null : sliceFrom(rec, [[node, ALL]], { steering });
}
