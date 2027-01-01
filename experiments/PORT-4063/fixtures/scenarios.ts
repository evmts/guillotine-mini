/** Scenarios with a known, planted cause. */
import fs from "node:fs";
import type { Engine, Scenario } from "../src/host.ts";
import type { Names } from "../src/labels.ts";

interface Contract { readonly code: string; readonly methods: Record<string, string>; readonly slots: Record<string, string> }
export type Contracts = Record<"Token" | "Payroll", Contract>;
export const loadContracts = (): Contracts => JSON.parse(fs.readFileSync(new URL("./contracts.json", import.meta.url), "utf8")) as Contracts;

const word = (v: bigint | number): string => BigInt(v).toString(16).padStart(64, "0");
const addr = (tail: number, lead: string): string => `0x${lead}${tail.toString(16).padStart(40 - lead.length, "0")}`;
export const TOKEN = addr(1, "70ce");
export const PAYROLL = addr(2, "9a11");
export const PAYER = addr(3, "aa1ce");
export const TREASURY = addr(4, "77ea");
export const staffAt = (i: number): string => addr(i + 1, "5caff");
const NOW = 1_800_000_000n;

/** Storage slot of mapping[key], hashed by the EVM itself. */
export function mapSlot(engine: Engine, key: string | bigint, slot: string | bigint): string {
  const h = "0x00000000000000000000000000000000000000fe";
  return engine.run({
    hardfork: "osaka", caller: h, to: h, value: 0n, gas: 100_000n, data: `0x${word(BigInt(key))}${word(BigInt(slot))}`,
    accounts: { [h]: { code: "0x365f5f37365f205f5260205ff3" } },
  }).output;
}

export interface PayrollOptions {
  readonly staff: number;
  readonly pay?: (i: number) => bigint;
  readonly balance?: bigint;
  readonly allowance?: bigint;
  readonly frozen?: number;
  readonly deadline?: bigint;
  readonly feeBps?: bigint;
  readonly gas?: bigint;
  readonly quiet?: boolean;
}

export function payroll(engine: Engine, contracts: Contracts, o: PayrollOptions): Scenario {
  const pay = Array.from({ length: o.staff }, (_, i) => (o.pay ? o.pay(i) : 1_000n));
  const staff = Array.from({ length: o.staff }, (_, i) => staffAt(i));
  const list = (items: ReadonlyArray<string | bigint>): string => word(items.length) + items.map((x) => word(BigInt(x))).join("");
  const head = o.quiet ? 3 : 4;
  const selector = contracts.Payroll.methods[o.quiet ? "runQuietly(address,address[],uint256[])" : "run(address,address[],uint256[],uint256)"] as string;
  const payAt = head * 32 + 32 + o.staff * 32;
  const data = `0x${selector}${word(BigInt(PAYER))}${word(head * 32)}${word(payAt)}${o.quiet ? "" : word(o.deadline ?? NOW + 60n)}${list(staff)}${list(pay)}`;
  const tokenStorage: Record<string, bigint> = {
    [mapSlot(engine, PAYER, 0n)]: o.balance ?? 10n ** 24n,
    [mapSlot(engine, PAYROLL, mapSlot(engine, PAYER, 1n))]: o.allowance ?? 10n ** 24n,
  };
  if (o.frozen !== undefined) tokenStorage[mapSlot(engine, staffAt(o.frozen), 0n)] = 1n << 192n;
  return {
    hardfork: "osaka", caller: PAYER, to: PAYROLL, data, value: 0n, gas: o.gas ?? 1_000_000_000n, block: { timestamp: NOW },
    accounts: {
      [PAYROLL]: {
        code: contracts.Payroll.code,
        storage: { [`0x${word(0)}`]: BigInt(TOKEN) | ((o.feeBps ?? 25n) << 160n), [`0x${word(1)}`]: BigInt(TREASURY) },
      },
      [TOKEN]: { code: contracts.Token.code, storage: tokenStorage },
    },
  };
}

export function payrollNames(contracts: Contracts, o: Pick<PayrollOptions, "staff" | "quiet">): Names {
  const calldata: Record<number, string> = { 4: "payer", 36: "staff offset", 68: "pay offset" };
  const base = 4 + (o.quiet ? 3 : 4) * 32;
  if (!o.quiet) calldata[100] = "deadline";
  calldata[base] = "staff.length";
  calldata[base + 32 + o.staff * 32] = "pay.length";
  for (let i = 0; i < o.staff; i++) {
    calldata[base + 32 + i * 32] = `staff[${i}]`;
    calldata[base + 64 + (o.staff + i) * 32] = `pay[${i}]`;
  }
  return {
    contracts: { [TOKEN]: "Token", [PAYROLL]: "Payroll" }, calldata,
    slots: { Token: contracts.Token.slots, Payroll: contracts.Payroll.slots },
    people: { [PAYER]: "payer", [TREASURY]: "treasury", ...Object.fromEntries(Array.from({ length: o.staff }, (_, i) => [staffAt(i), `staff[${i}]`])) },
  };
}
