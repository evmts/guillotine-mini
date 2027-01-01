/**
 * Local demo server. Serves the page and a mock JSON-RPC endpoint per fixture, so nothing leaves this machine.
 * PLAYGROUND_ENTRY=<file that renders WasmPlayground into #root> also serves today's page at /playground.
 */
import { WASM_PATH, newEngine } from "../test/engine.ts";
import { type PayrollOptions, loadContracts, payroll, payrollNames } from "../fixtures/scenarios.ts";
import type { Scenario } from "../src/index.ts";

const engine = await newEngine();
const contracts = loadContracts();
const big = 200;
const FIXTURES: Record<string, [string, PayrollOptions]> = {
  short: ["Payroll for 200 staff, balance one unit short", { staff: big, balance: BigInt(big) * 1_002n - 1n }],
  hidden: ["Frozen account behind a try/catch", { staff: 40, frozen: 31, quiet: true }],
  both: ["Balance and allowance both too low", { staff: 12, balance: 5_000n, allowance: 3_000n }],
  deadline: ["Expired deadline", { staff: 3, deadline: 1_799_990_000n }],
  gas: ["Gas limit too low", { staff: 20, gas: 400_000n }],
  huge: ["Payroll for 800 staff, balance one unit short", { staff: 800, balance: 800n * 1_002n - 1n }],
};
const scenarios = new Map<string, Scenario>(Object.entries(FIXTURES).map(([id, [, o]]) => [id, payroll(engine, contracts, o)]));
const jobs = Object.fromEntries(Object.entries(FIXTURES).map(([id, [title, o]]) => {
  const { accounts: _state, ...call } = scenarios.get(id) as Scenario;
  return [id, { title, job: { rpc: `/rpc/${id}`, call, names: payrollNames(contracts, { staff: o.staff, quiet: o.quiet ?? false }) } }];
}));

function rpc(s: Scenario, method: string, params: string[]): string | object | null {
  const hex = (v: bigint): string => `0x${v.toString(16)}`;
  const account = s.accounts[(params[0] ?? "").toLowerCase()];
  if (method === "eth_getStorageAt") return `0x${(account?.storage?.[params[1] ?? ""] ?? 0n).toString(16).padStart(64, "0")}`;
  if (method === "eth_getCode") return account?.code ?? "0x";
  if (method === "eth_getBalance") return hex(account?.balance ?? 0n);
  if (method === "eth_getTransactionCount") return hex(account?.nonce ?? 0n);
  if (method === "eth_getBlockByNumber") return { number: "0x1", timestamp: hex(s.block?.timestamp ?? 0n), gasLimit: "0x1c9c380", baseFeePerGas: "0x0" };
  return null;
}

async function bundle(entry: string): Promise<string> {
  const built = await Bun.build({ entrypoints: [entry], target: "browser", minify: true, define: { "process.env.NODE_ENV": '"production"' } });
  if (!built.success) throw new AggregateError(built.logs, `bundling ${entry}`);
  return (built.outputs[0] as Blob).text();
}
const at = (p: string): string => new URL(p, import.meta.url).pathname;
const scripts: Record<string, string> = { "/main.js": await bundle(at("main.ts")), "/worker.js": await bundle(at("worker.ts")) };
if (process.env.PLAYGROUND_ENTRY) scripts["/playground.js"] = await bundle(process.env.PLAYGROUND_ENTRY);

const js = { headers: { "content-type": "text/javascript" } };
const server = Bun.serve({
  port: Number(process.env.PORT ?? 4063), hostname: "127.0.0.1",
  async fetch(request) {
    const { pathname } = new URL(request.url);
    const script = scripts[pathname];
    if (script) return new Response(script, js);
    if (pathname === "/") return new Response(Bun.file(at("index.html")));
    if (pathname === "/playground") return new Response('<!doctype html><title>today</title><div id="root"></div><script type="module" src="/playground.js"></script>', { headers: { "content-type": "text/html" } });
    if (pathname === "/wasm/guillotine_mini.wasm") return new Response(Bun.file(WASM_PATH), { headers: { "content-type": "application/wasm" } });
    if (pathname === "/jobs.json") return new Response(JSON.stringify(jobs, (_k, v: unknown) => (typeof v === "bigint" ? v.toString() : v)), { headers: { "content-type": "application/json" } });
    const s = pathname.startsWith("/rpc/") ? scenarios.get(pathname.slice(5)) : undefined;
    if (s && request.method === "POST") {
      const { id, method, params } = (await request.json()) as { id: number; method: string; params: string[] };
      return Response.json({ jsonrpc: "2.0", id, result: rpc(s, method, params) });
    }
    return new Response("not found", { status: 404 });
  },
});
console.log(`http://127.0.0.1:${server.port}`);
