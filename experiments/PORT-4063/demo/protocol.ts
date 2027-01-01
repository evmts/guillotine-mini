import type { Names } from "../src/labels.ts";
import type { MachineState, Scenario } from "../src/host.ts";

export interface Job { readonly rpc: string; readonly call: Omit<Scenario, "accounts">; readonly names: Names }
export type Request =
  | { readonly type: "explain"; readonly job: Job }
  | { readonly type: "apply"; readonly flip: number }
  | { readonly type: "repair" }
  | { readonly type: "state"; readonly step: number };
export interface FlipView { readonly input: string; readonly from: string; readonly to: string; readonly effect: string }
export interface Columns { readonly op: Uint8Array; readonly pc: Uint32Array; readonly depth: Uint16Array; readonly gas: Float64Array; readonly causes: Int32Array }
export type Reply =
  | { readonly type: "ready" }
  | { readonly type: "recorded"; readonly success: boolean; readonly steps: number; readonly ms: number }
  | { readonly type: "explained"; readonly verdict: string; readonly detail: string; readonly flips: FlipView[]; readonly columns: Columns; readonly runs: number; readonly ms: number }
  | { readonly type: "succeeded"; readonly gasUsed: string }
  | { readonly type: "repaired"; readonly fixed: boolean; readonly edits: FlipView[]; readonly ms: number }
  | { readonly type: "state"; readonly state: MachineState; readonly ms: number }
  | { readonly type: "error"; readonly message: string };
