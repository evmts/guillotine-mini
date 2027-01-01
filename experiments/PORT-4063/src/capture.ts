/**
 * Explain a call against remote state.
 *
 * Runs speculatively with unknown state read as zero, collects everything the run touched that we do
 * not hold, fetches all of it at once, and repeats until a run touches nothing unknown. Results are
 * only reported from closed runs. A what-if run can go further than the failed one, so every
 * reported flip is closed the same way.
 */
import { type StateProvider, bytesToHex } from "@tevm/guillotine-mini";
import type { Account, Engine, Recording, Scenario } from "./host.ts";
import { type ExplainOptions, type Explanation, type Repair, explainFailure, repair } from "./explain.ts";
import type { Recorder } from "./recorder.ts";

type Hex = `0x${string}`;
interface Want { readonly address: string; readonly slot?: string; readonly field: "slot" | "code" | "balance" }

export class RemoteState {
  requests = 0;
  /** Request batches awaited one after another: what network latency multiplies. */
  rounds = 0;
  private readonly engine: Engine;
  private readonly provider: StateProvider;
  private readonly blockTag: string;
  private readonly parallel: number;

  constructor(engine: Engine, provider: StateProvider, blockTag = "latest", parallel = 64) {
    this.engine = engine;
    this.provider = provider;
    this.blockTag = blockTag;
    this.parallel = parallel;
  }

  /** Add state until `s` runs without touching anything unknown. Returns `s` itself if it already does. */
  async close(s: Scenario): Promise<Scenario> {
    for (let next = s; ;) {
      const wants = unknown(next, this.engine.record(next).recorder);
      if (wants.length === 0) return next;
      for (let i = 0; i < wants.length; i += this.parallel) {
        this.rounds++;
        const batch = await Promise.all(wants.slice(i, i + this.parallel).map((w) => this.fetch(w)));
        for (const [address, account] of batch) next = merge(next, { [address]: account });
      }
    }
  }

  private async fetch(w: Want): Promise<[string, Account]> {
    this.requests++;
    const address = w.address as Hex;
    if (w.field === "code") return [address, { code: bytesToHex(await this.provider.getCode(address, this.blockTag)) }];
    if (w.field === "balance") return [address, { balance: await this.provider.getBalance(address, this.blockTag) }];
    const v = await this.provider.getStorageAt(address, w.slot as Hex, this.blockTag);
    return [address, { storage: { [w.slot as string]: BigInt(v === "0x" ? 0 : v) } }];
  }

  capture(call: Omit<Scenario, "accounts">): Promise<Scenario> { return this.close({ ...call, accounts: {} }); }

  /** Close each run, then carry only the newly learned state back to `base`. */
  private async widen(base: Scenario, runs: ReadonlyArray<Scenario>): Promise<Scenario> {
    let next = base;
    for (const run of runs) {
      const s = merge(run, next.accounts);
      const closed = await this.close(s);
      if (closed !== s) next = merge(next, closed.accounts);
    }
    return next;
  }

  async explain(start: Scenario, options: ExplainOptions = {}): Promise<{ scenario: Scenario; recording: Recording; why: Explanation | null }> {
    for (let scenario = await this.close(start); ;) {
      const recording = this.engine.record(scenario);
      const why = explainFailure(this.engine, scenario, recording, options);
      const wider = why ? await this.widen(scenario, why.flips.map((f) => f.scenario)) : scenario;
      if (wider === scenario) return { scenario, recording, why };
      scenario = wider;
    }
  }

  async repair(start: Scenario, options: ExplainOptions = {}): Promise<{ scenario: Scenario; fix: Repair }> {
    for (let scenario = await this.close(start); ;) {
      const fix = repair(this.engine, scenario, options);
      const tried = fix.fixed ? [] : (fix.steps.at(-1)?.flips ?? []).map((f) => f.scenario);
      const wider = await this.widen(scenario, [...tried, fix.scenario]);
      if (wider === scenario) return { scenario, fix };
      scenario = wider;
    }
  }
}

/** Precompiles have no state worth fetching. */
const isPrecompile = (address: string): boolean => BigInt(address) <= 0x100n;

function unknown(s: Scenario, { touched }: Recorder): Want[] {
  const wants: Want[] = [];
  for (const key of touched.slots) {
    const [address, slot] = key.split("|") as [string, string];
    if (s.accounts[address]?.storage?.[slot] === undefined) wants.push({ address, slot, field: "slot" });
  }
  const paid = s.value > 0n ? [s.to, s.caller] : [];
  for (const address of new Set([s.to, ...touched.code])) {
    if (!isPrecompile(address) && s.accounts[address]?.code === undefined) wants.push({ address, field: "code" });
  }
  for (const address of new Set([...paid, ...touched.balances])) {
    if (!isPrecompile(address) && s.accounts[address]?.balance === undefined) wants.push({ address, field: "balance" });
  }
  return wants;
}

/** Add state to a scenario without replacing anything it already holds. */
function merge(s: Scenario, extra: Readonly<Record<string, Account>>): Scenario {
  const accounts = { ...s.accounts };
  for (const [a, add] of Object.entries(extra)) {
    const old = accounts[a];
    accounts[a] = { ...add, ...old, storage: { ...add.storage, ...old?.storage } };
  }
  return { ...s, accounts };
}
