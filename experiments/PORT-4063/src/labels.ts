/** Human names for inputs. Mapping keys are recovered from the hashes the run itself computed. */
import type { Recorder } from "./recorder.ts";
import type { InputRoot } from "./slice.ts";
import { Kind } from "./graph.ts";

export interface Names {
  /** address -> contract name */
  readonly contracts?: Readonly<Record<string, string>>;
  /** contract name -> "slot", "slot@byte" or "slot[]@byte" -> variable or member name */
  readonly slots?: Readonly<Record<string, Readonly<Record<string, string>>>>;
  /** calldata byte offset -> argument name */
  readonly calldata?: Readonly<Record<number, string>>;
  /** address -> label, for mapping keys */
  readonly people?: Readonly<Record<string, string>>;
}

const toHex = (b: Uint8Array): string => Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");

export function describeRoot(rec: Recorder, r: InputRoot, names: Names = {}): string {
  if (r.kind === "env") return ENV[r.name] ?? r.name;
  if (r.kind === "calldata") {
    const label = names.calldata?.[r.start] ?? names.calldata?.[r.start - ((r.start - 4) % 32)];
    return label ?? (r.start === 0 && r.len <= 4 ? "function selector" : `calldata bytes ${r.start}-${r.start + r.len - 1}`);
  }
  const contract = names.contracts?.[r.address] ?? r.address;
  const vars = names.slots?.[contract] ?? {};
  const at = 32 - r.byte - r.len;
  const slot = BigInt(r.slot);
  const own = packedName(vars, slot.toString(), at);
  if (own) return `${contract}.${own}`;
  // Repair steps can come from another run with different node numbering.
  const node = r.slotNode < rec.graph.count && rec.graph.big(r.slotNode) === slot ? r.slotNode : -1;
  const base = slotName(rec, node, slot, vars, names);
  const member = packedName(vars, `${baseSlot(rec, node, slot)}[]`, at);
  const range = r.len < 32 ? ` (bytes ${r.byte}-${r.byte + r.len - 1})` : "";
  return `${contract}.${base}${member ? `.${member}` : range}`;
}

/** The variable whose first byte is closest below `at` in the slot. */
function packedName(vars: Readonly<Record<string, string>>, slot: string, at: number): string | undefined {
  for (let o = at; o > 0; o--) if (vars[`${slot}@${o}`]) return vars[`${slot}@${o}`];
  return vars[slot];
}

function baseSlot(rec: Recorder, node: number, slot: bigint): string {
  const pre = rec.preimages.get(node) ?? rec.preimages.get(findHash(rec, slot, Number.POSITIVE_INFINITY) ?? -1);
  return pre?.length === 64 ? BigInt(`0x${toHex(pre.subarray(32))}`).toString() : "";
}

function slotName(rec: Recorder, node: number, slot: bigint, vars: Readonly<Record<string, string>>, names: Names): string {
  const direct = vars[slot.toString()];
  if (direct) return direct;
  const g = rec.graph;
  const pre = rec.preimages.get(node);
  if (pre?.length === 64) {
    const base = BigInt(`0x${toHex(pre.subarray(32))}`);
    const inner = findHash(rec, base, node);
    const outer = inner === null ? vars[base.toString()] ?? `slot${base}` : slotName(rec, inner, base, vars, names);
    return `${outer}[${keyName(toHex(pre.subarray(0, 32)), names)}]`;
  }
  if (pre?.length === 32) return `${vars[BigInt(`0x${toHex(pre)}`).toString()] ?? `slot${BigInt(`0x${toHex(pre)}`)}`}[0]`;
  if (g.kind[node] === Kind.Op && g.op[node] === 0x01) {
    for (let i = 0; i < 2; i++) {
      const dep = g.depNode[(g.depStart[node] as number) + i] as number;
      if (rec.preimages.has(dep)) return `${slotName(rec, dep, g.big(dep), vars, names)}+${slot - g.big(dep)}`;
    }
  }
  const known = findHash(rec, slot, Number.POSITIVE_INFINITY);
  return known !== null && known !== node ? slotName(rec, known, slot, vars, names) : `slot ${slot < 1n << 64n ? slot : `0x${slot.toString(16)}`}`;
}

/** The hash node that produced `value`, for nested mappings. */
function findHash(rec: Recorder, value: bigint, before: number): number | null {
  if (value < 1n << 64n) return null;
  for (const node of rec.preimages.keys()) if (node < before && rec.graph.big(node) === value) return node;
  return null;
}

function keyName(word: string, names: Names): string {
  const v = BigInt(`0x${word}`);
  if (v < 1n << 64n) return v.toString();
  if (word.startsWith("0".repeat(24))) {
    const a = `0x${word.slice(24)}`;
    return names.people?.[a] ?? names.contracts?.[a] ?? `${a.slice(0, 6)}..${a.slice(-4)}`;
  }
  return `0x${v.toString(16)}`;
}

const ENV: Readonly<Record<string, string>> = {
  gas: "gas limit", value: "msg.value", caller: "msg.sender", origin: "tx.origin", timestamp: "block.timestamp",
  blockNumber: "block.number", gasPrice: "tx.gasprice", calldatasize: "calldata length", baseFee: "block.basefee",
};
