// Loopback JSON-RPC fixture with injected delay. Runs as a child process so its timers
// do not share an event loop with the code being measured.
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { createEvm } from "@tevm/guillotine-mini";
import { buildWorld } from "./workloads.mjs";

const world = buildWorld();
const wasm = await WebAssembly.compile(readFileSync(new URL(import.meta.resolve("@tevm/guillotine-mini/wasm"))));
let cfg, stats, head, rng;
function reset(next = {}) {
  cfg = { rtt: 0, jitter: 0, perItemMs: 0, batch: true, maxBatch: 1000, failEvery: 0, blockEveryMs: 0, accessList: true, ...next };
  stats = { http: 0, items: 0, methods: {}, bytesOut: 0, log: [] };
  head = { base: world.block.number, t0: Date.now() };
  rng = 12345;
}
reset();
const rand = () => ((rng = (Math.imul(rng, 1103515245) + 12345) & 0x7fffffff) / 0x7fffffff);
const headNumber = () => head.base + (cfg.blockEveryMs ? Math.floor((Date.now() - head.t0) / cfg.blockEveryMs) : 0);
const resolve = (tag) => (tag === undefined || tag === "latest" ? headNumber() : Number(BigInt(tag)));
const word = (v) => `0x${BigInt(v).toString(16).padStart(64, "0")}`;

function storage(address, slot, number) {
  const acct = world.accounts[address.toLowerCase()];
  const value = acct?.storage[word(slot)] ?? word(0);
  // Every block bumps slots a and b of the adverse contract by the same amount.
  const s = word(slot);
  if (address.toLowerCase() === world.adverse && (s === world.gapSlots.a || s === world.gapSlots.b)) {
    return word(BigInt(value) + BigInt(number - world.block.number) * 7n);
  }
  return value;
}
const local = (number) => ({
  getStorageAt: async (a, s) => storage(a, s, number),
  getBalance: async (a) => BigInt(world.accounts[a.toLowerCase()]?.balance ?? 0),
  getCode: async (a) => Uint8Array.from(Buffer.from((world.accounts[a.toLowerCase()]?.code ?? "0x").slice(2), "hex")),
  getTransactionCount: async (a) => BigInt(world.accounts[a.toLowerCase()]?.nonce ?? 0),
});
const header = (n) => ({
  number: `0x${n.toString(16)}`, timestamp: `0x${(world.block.timestamp + n - world.block.number).toString(16)}`,
  gasLimit: "0x2255100", baseFeePerGas: "0x3b9aca00", miner: `0x${"11".repeat(20)}`, mixHash: `0x${"22".repeat(32)}`,
});
async function answer({ method, params }) {
  const acct = typeof params[0] === "string" ? world.accounts[params[0].toLowerCase()] : undefined;
  switch (method) {
    case "eth_getStorageAt": return storage(params[0], params[1], resolve(params[2]));
    case "eth_getBalance": return acct?.balance ?? "0x0";
    case "eth_getCode": return acct?.code ?? "0x";
    case "eth_getTransactionCount": return `0x${(acct?.nonce ?? 0).toString(16)}`;
    case "eth_getBlockByNumber": return header(resolve(params[0]));
    case "eth_createAccessList": {
      if (!cfg.accessList) throw new Error("method not available");
      const [tx, tag] = params, h = header(resolve(tag));
      const evm = await createEvm({ wasm, stateProvider: local(resolve(tag)), blockContext: { blockNumber: BigInt(h.number), timestamp: BigInt(h.timestamp), baseFee: BigInt(h.baseFeePerGas), gasLimit: BigInt(h.gasLimit) } });
      try { return { accessList: (await evm.createAccessList({ caller: tx.from, origin: tx.from, to: tx.to, data: tx.data, gas: BigInt(tx.gas) })).accessList }; }
      finally { evm.dispose(); }
    }
    default: throw new Error(`unsupported ${method}`);
  }
}
async function one(req) {
  stats.items++; stats.methods[req.method] = (stats.methods[req.method] ?? 0) + 1;
  if (stats.log.length < 5000) stats.log.push([req.method, ...req.params.map((p) => (typeof p === "string" ? p : "{}"))].join(" "));
  if (cfg.failEvery && stats.items % cfg.failEvery === 0) return { jsonrpc: "2.0", id: req.id, error: { code: -32005, message: "rate limited" } };
  try { return { jsonrpc: "2.0", id: req.id, result: await answer(req) }; }
  catch (e) { return { jsonrpc: "2.0", id: req.id, error: { code: -32000, message: e.message } }; }
}
const server = createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", async () => {
    const send = (payload) => { const s = JSON.stringify(payload); stats.bytesOut += s.length; res.setHeader("content-type", "application/json"); res.end(s); };
    const payload = JSON.parse(body);
    if (req.url === "/control") {
      if (payload.reset) reset(payload.reset);
      return send(stats);
    }
    stats.http++;
    const items = Array.isArray(payload) ? payload : [payload];
    const delay = cfg.rtt + rand() * cfg.jitter + items.length * cfg.perItemMs;
    if (delay) await new Promise((r) => setTimeout(r, delay));
    if (Array.isArray(payload) && (!cfg.batch || payload.length > cfg.maxBatch)) return send({ jsonrpc: "2.0", id: null, error: { code: -32600, message: "batch not accepted" } });
    const out = [];
    for (const item of items) out.push(await one(item));
    send(Array.isArray(payload) ? out : out[0]);
  });
});
process.stdin.resume().on("end", () => process.exit(0)); // die with the parent
server.keepAliveTimeout = 60_000;
server.listen(0, "127.0.0.1", () => console.log(JSON.stringify({ port: server.address().port })));
