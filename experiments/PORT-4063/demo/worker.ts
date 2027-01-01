import { createJsonRpcProvider } from "@tevm/guillotine-mini";
import {
  Engine, type Explanation, type Flip, type Recording, RemoteState, type Scenario, describeRoot,
} from "../src/index.ts";
import type { Columns, FlipView, Job, Reply, Request } from "./protocol.ts";

const scope = self as unknown as { onmessage: ((e: MessageEvent<Request>) => void) | null; postMessage(m: Reply, transfer?: Transferable[]): void };
const wasm = await (await fetch("/wasm/guillotine_mini.wasm")).arrayBuffer();
const engine = await Engine.create(new Uint8Array(wasm));
let job: Job;
let remote: RemoteState;
let scenario: Scenario;
let recording: Recording;
let why: Explanation | null = null;

const name = (f: Flip): string => describeRoot(recording.recorder, f.root, job.names);
function show(v: bigint, input: string): string {
  if (input === "block.timestamp" || input === "deadline") return `${v} (${new Date(Number(v) * 1000).toISOString().slice(0, 16)}Z)`;
  return v < 1n << 96n ? v.toLocaleString("en-US") : `0x${v.toString(16)}`;
}
const view = (f: Flip): FlipView => ({
  input: name(f), from: show(f.from, name(f)), to: show(f.to, name(f)),
  effect: f.effect === "succeeds" ? "Transaction succeeds" : "Passes this check, fails later",
});

function columns(e: Explanation): Columns {
  const { graph: g, frames } = recording.recorder;
  const depth = new Uint16Array(frames.length);
  for (const f of frames) depth[f.id] = f.parent < 0 ? 1 : (depth[f.parent] as number) + 1;
  const causes = new Set(e.slice.nodes.map((n) => g.step[n] as number).filter((s) => s >= 0));
  causes.add(e.failure.haltStep);
  return {
    op: g.stepOp.slice(0, g.steps), pc: g.stepPc.slice(0, g.steps), gas: g.stepGas.slice(0, g.steps),
    depth: Uint16Array.from({ length: g.steps }, (_, i) => depth[g.stepFrame[i] as number] as number), causes: Int32Array.from(causes).sort(),
  };
}

function verdict(e: Explanation): [string, string] {
  const { recorder } = recording;
  const contract = job.names.contracts?.[e.failure.frame.codeAddress] ?? e.failure.frame.codeAddress;
  const depth = e.failure.frame.parent < 0 ? "" : " in a nested call";
  if (e.comparison === null && e.failure.halt === "exceptional") return [`${contract} stopped abnormally${depth}`, "The transaction ran out of gas or hit an illegal operation."];
  const nearest = e.flips.find((f) => f.effect === "succeeds") ?? e.flips[0];
  const about = nearest ? name(nearest) : "an input";
  const c = e.comparison;
  const sentence = `${contract} rejected ${about}${depth}`;
  return [sentence, c ? `The failing check compared ${show(c.left, about)} with ${show(c.right, about)}.` : `The failing check read ${e.slice.roots.map((r) => describeRoot(recorder, r, job.names)).slice(0, 4).join(", ")}.`];
}

async function explain(): Promise<void> {
  const t0 = performance.now();
  ({ scenario, recording, why } = await remote.explain(scenario));
  scope.postMessage({ type: "recorded", success: recording.success, steps: recording.recorder.graph.steps, ms: recording.ms });
  if (!why) return scope.postMessage({ type: "succeeded", gasUsed: recording.gasUsed.toLocaleString("en-US") });
  const [headline, detail] = verdict(why);
  const cols = columns(why);
  scope.postMessage(
    { type: "explained", verdict: headline, detail, flips: why.flips.map(view), columns: cols, runs: why.runs, ms: performance.now() - t0 },
    [cols.op.buffer, cols.pc.buffer, cols.depth.buffer, cols.gas.buffer, cols.causes.buffer],
  );
}

async function handle(m: Request): Promise<void> {
  if (m.type === "explain") {
    job = m.job;
    remote = new RemoteState(engine, createJsonRpcProvider(job.rpc));
    scenario = { ...job.call, accounts: {} };
    await explain();
  } else if (m.type === "apply") {
    const flip = why?.flips[m.flip];
    if (flip) { scenario = flip.scenario; await explain(); }
  } else if (m.type === "repair") {
    const t0 = performance.now();
    const found = await remote.repair(scenario, { allow: (r) => r.kind === "storage" });
    scenario = found.scenario;
    const { fix } = found;
    scope.postMessage({ type: "repaired", fixed: fix.fixed, edits: fix.edits.map(view), ms: performance.now() - t0 });
  } else {
    const t0 = performance.now();
    scope.postMessage({ type: "state", state: engine.stateAt(scenario, m.step), ms: performance.now() - t0 });
  }
}
let queue = Promise.resolve();
scope.onmessage = (e) => {
  queue = queue.then(() => handle(e.data)).catch((error: unknown) => scope.postMessage({ type: "error", message: error instanceof Error ? error.message : String(error) }));
};
scope.postMessage({ type: "ready" });
