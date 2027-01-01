import { NAMES } from "../src/opcodes.ts";
import type { Columns, Job, Reply, Request } from "./protocol.ts";

const el = <T extends HTMLElement>(id: string): T => document.getElementById(id) as T;
const ROW = 22;
const worker = new Worker("/worker.js", { type: "module" });
const send = (m: Request): void => worker.postMessage(m, []);
type Raw = { rpc: string; call: Record<string, string | Record<string, string>>; names: Job["names"] };
const jobs = (await (await fetch("/jobs.json")).json()) as Record<string, { title: string; job: Raw }>;
let columns: Columns | null = null;
let current = -1;
let started = 0;

for (const [id, { title }] of Object.entries(jobs)) el<HTMLSelectElement>("pick").add(new Option(title, id));
el<HTMLSelectElement>("pick").value = new URLSearchParams(location.search).get("job") ?? Object.keys(jobs)[0] ?? "";

/** JSON has no bigint, so numbers arrive as decimal strings. */
function revive({ rpc, call, names }: Raw): Job {
  const { value, gas, block, ...rest } = call as { value: string; gas: string; block: Record<string, string> } & Record<string, string>;
  const strings = rest as unknown as { hardfork: string; caller: string; to: string; data: string };
  return { rpc: new URL(rpc, location.href).href, names, call: { ...strings, value: BigInt(value), gas: BigInt(gas), block: Object.fromEntries(Object.entries(block).map(([k, v]) => [k, BigInt(v)])) } };
}

const visible = (): number => (columns ? (el<HTMLInputElement>("only").checked ? columns.causes.length : columns.op.length) : 0);
const stepAt = (row: number): number => (el<HTMLInputElement>("only").checked ? (columns?.causes[row] as number) : row);

/** Only the rows on screen exist in the page, whatever the length of the run. */
function paint(): void {
  const view = el("view");
  const rows = el("rows");
  if (!columns) return;
  rows.style.height = `${visible() * ROW}px`;
  const first = Math.max(0, Math.floor(view.scrollTop / ROW) - 4);
  const last = Math.min(visible(), first + Math.ceil(view.clientHeight / ROW) + 8);
  const causes = new Set<number>(columns.causes);
  rows.replaceChildren(...Array.from({ length: Math.max(0, last - first) }, (_, i) => {
    const step = stepAt(first + i);
    const b = document.createElement("button");
    b.type = "button";
    b.className = "row";
    b.style.top = `${(first + i) * ROW}px`;
    b.dataset.cause = String(causes.has(step));
    b.setAttribute("aria-current", String(step === current));
    const c = columns as Columns;
    for (const text of [step, `d${c.depth[step]}`, `0x${(c.pc[step] as number).toString(16)}`, NAMES[c.op[step] as number], c.gas[step]]) {
      const cell = document.createElement("span");
      cell.textContent = String(text);
      b.append(cell);
    }
    b.onclick = () => { current = step; paint(); send({ type: "state", step }); };
    return b;
  }));
}

function onReply(m: Reply): void {
  if (m.type === "recorded") el("status").textContent = `${m.steps.toLocaleString("en-US")} steps recorded in ${m.ms.toFixed(0)} ms`;
  if (m.type === "explained") {
    el("verdict").textContent = m.verdict;
    el("detail").textContent = m.detail;
    el("fix").textContent = "";
    columns = m.columns;
    current = -1;
    el("flips").replaceChildren(...m.flips.map((f, i) => {
      const tr = document.createElement("tr");
      for (const text of [f.input, f.from, f.to, f.effect]) tr.insertCell().textContent = text;
      const apply = document.createElement("button");
      apply.type = "button";
      apply.textContent = "Apply";
      apply.setAttribute("aria-label", `Set ${f.input} to ${f.to}`);
      apply.onclick = () => send({ type: "apply", flip: i });
      tr.insertCell().append(apply);
      return tr;
    }));
    el("answer").hidden = false;
    el("status").textContent += `, explained with ${m.runs} what-if runs in ${m.ms.toFixed(0)} ms`;
    el("view").scrollTop = Math.max(0, visible() * ROW);
    paint();
    requestAnimationFrame(() => { document.body.dataset.done = String(performance.now() - started); });
  }
  if (m.type === "succeeded") {
    el("verdict").textContent = "The transaction succeeds";
    el("detail").textContent = `${m.gasUsed} gas used.`;
    el("answer").hidden = true;
    document.body.dataset.done = String(performance.now() - started);
  }
  if (m.type === "repaired") {
    el("fix").textContent = m.fixed ? m.edits.map((e) => `${e.input}: ${e.from} → ${e.to}`).join("; ") : "No fix found by changing contract state alone.";
  }
  if (m.type === "state") {
    const s = m.state;
    const memory = (s.memory.slice(2).match(/.{64}/g) ?? []).map((w, i) => `${(i * 32).toString(16).padStart(4, "0")}  ${w}`).join("\n");
    el("state").textContent = `step ${s.step}  pc 0x${s.pc.toString(16)}  gas ${s.gas}\n${s.address}\n\nStack, top first\n${[...s.stack].reverse().join("\n")}\n\nMemory\n${memory}`;
    el("state").dataset.step = String(s.step);
  }
  if (m.type === "error") {
    el("verdict").textContent = "This run could not be explained";
    el("detail").textContent = m.message;
    document.body.dataset.done = "error";
  }
}

worker.onmessage = (e: MessageEvent<Reply>) => (e.data.type === "ready" ? run() : onReply(e.data));
function run(): void {
  const picked = jobs[el<HTMLSelectElement>("pick").value];
  if (!picked) return;
  delete document.body.dataset.done;
  el("verdict").textContent = "Running…";
  el("detail").textContent = "";
  el("answer").hidden = true;
  started = performance.now();
  send({ type: "explain", job: revive(picked.job) });
}
el("form").onsubmit = (e) => { e.preventDefault(); run(); };
el("repair").onclick = () => { el("fix").textContent = "Searching…"; send({ type: "repair" }); };
el("only").onchange = paint;
el("view").onscroll = paint;
