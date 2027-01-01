/** JSON-RPC reads for one block: batched when the endpoint allows it, parallel otherwise. */
import { KnownState } from "./scout.mjs";

const fromHex = (h) => {
  const s = h.slice(2), out = new Uint8Array(s.length >> 1);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.substr(i * 2, 2), 16);
  return out;
};
const quantity = (v, what) => {
  if (typeof v !== "string") throw new Error(`RPC ${what} returned a non-string value`);
  return v === "0x" || v === "" ? 0n : BigInt(v);
};

export class RpcClient {
  constructor(url, { fetch: fetchFn = globalThis.fetch, headers = {}, maxBatch = 100, concurrency = 16 } = {}) {
    if (![maxBatch, concurrency].every(n => Number.isSafeInteger(n) && n > 0)) throw new RangeError("invalid RPC limits");
    Object.assign(this, { url, fetchFn, headers, maxBatch, concurrency, id: 1, batching: true, batchRefusals: 0 });
  }
  async post(body) {
    const res = await this.fetchFn(this.url, { method: "POST", headers: { "content-type": "application/json", ...this.headers }, body: JSON.stringify(body) });
    if (!res.ok) throw new Error(`RPC HTTP ${res.status}`);
    return res.json();
  }
  async single(method, params) {
    const r = await this.post({ jsonrpc: "2.0", id: this.id++, method, params });
    if (r?.error) throw new Error(`RPC ${method} error ${r.error.code}: ${r.error.message}`);
    return r.result;
  }
  /** Results in request order; a failed item is `undefined`, never a guess. */
  async many(requests) {
    const out = new Array(requests.length);
    const chunk = async (from) => {
      const part = requests.slice(from, from + this.maxBatch), base = this.id;
      this.id += part.length;
      let r;
      try { r = await this.post(part.map(([method, params], i) => ({ jsonrpc: "2.0", id: base + i, method, params }))); } catch { r = null; }
      if (!Array.isArray(r)) return false;
      const ids = new Set();
      for (const item of r) {
        if (!Number.isSafeInteger(item?.id) || item.id < base || item.id >= base + part.length || ids.has(item.id)) return false;
        ids.add(item.id);
      }
      if (ids.size !== part.length) return false;
      for (const item of r) if (!item.error) out[from + item.id - base] = item.result;
      return true;
    };
    if (this.batching && requests.length > 1) {
      const starts = [];
      for (let i = 0; i < requests.length; i += this.maxBatch) starts.push(i);
      const ok = await Promise.all(starts.map(chunk));
      if (ok.every(Boolean)) { this.batchRefusals = 0; return out; }
      // One refusal may be a blip; two in a row means the endpoint does not batch.
      if (++this.batchRefusals >= 2 || starts.length === 1) this.batching = false;
    }
    let next = 0;
    const lane = async () => {
      while (next < requests.length) {
        const i = next++;
        if (out[i] !== undefined) continue;
        try { out[i] = await this.single(...requests[i]); } catch { /* left undefined: the real run asks again and reports it */ }
      }
    };
    await Promise.all(Array.from({ length: Math.min(this.concurrency, requests.length) }, lane));
    return out;
  }
}

const METHOD = { storage: "eth_getStorageAt", code: "eth_getCode", balance: "eth_getBalance", nonce: "eth_getTransactionCount" };

/** State pinned to one block number. Doubles as a guillotine-mini StateProvider. */
export class PinnedState extends KnownState {
  constructor(client, block, tag) {
    super();
    Object.assign(this, { client, block, tag, late: 0, fetched: 0 });
  }
  request({ kind, address, slot }) {
    return [METHOD[kind], slot === undefined ? [`0x${address}`, this.tag] : [`0x${address}`, `0x${slot}`, this.tag]];
  }
  put({ kind, address, slot }, raw) {
    if (typeof raw !== "string") return;
    if (kind === "code") this.code.set(address, fromHex(raw));
    else if (kind === "storage") this.storage.set(address + slot, quantity(raw, kind));
    else this[kind].set(address, quantity(raw, kind));
  }
  async fetch(items) {
    const got = await this.client.many(items.map((m) => this.request(m)));
    this.fetched += items.length;
    items.forEach((m, i) => this.put(m, got[i]));
  }
  /** The authoritative run asked for something the scout never predicted. */
  async demand(kind, address, slot) {
    const m = { kind, address: address.slice(2).toLowerCase(), slot: slot?.slice(2).toLowerCase().padStart(64, "0") };
    const map = this[kind], key = m.address + (m.slot ?? "");
    if (!map.has(key)) {
      this.late++; this.fetched++;
      const raw = await this.client.single(...this.request(m));
      this.put(m, raw);
      if (!map.has(key)) throw new Error(`RPC ${METHOD[kind]} returned an invalid payload`);
    }
    return map.get(key);
  }
  provider() {
    return {
      getStorageAt: async (a, s) => `0x${(await this.demand("storage", a, s)).toString(16).padStart(64, "0")}`,
      getBalance: (a) => this.demand("balance", a),
      getCode: (a) => this.demand("code", a),
      getTransactionCount: (a) => this.demand("nonce", a),
      getBlockByNumber: async (tag) => {
        const key = typeof tag === "bigint" ? `0x${tag.toString(16)}` : tag;
        if (key === this.tag || key === "latest") return this.block;
        const raw = await this.client.single("eth_getBlockByNumber", [key, false]);
        return raw ? header(raw) : null;
      },
    };
  }
}

export async function pinState(client, blockTag = "latest") {
  if (typeof blockTag === "bigint") blockTag = `0x${blockTag.toString(16)}`;
  const raw = await client.single("eth_getBlockByNumber", [blockTag, false]);
  if (!raw) throw new Error(`block ${blockTag} not found`);
  const block = header(raw);
  return new PinnedState(client, block, `0x${block.number.toString(16)}`);
}

function header(raw) {
  return {
    hash: raw.hash,
    number: quantity(raw.number, "number"), timestamp: quantity(raw.timestamp, "timestamp"),
    gasLimit: quantity(raw.gasLimit ?? "0x1c9c380", "gasLimit"), baseFeePerGas: quantity(raw.baseFeePerGas ?? "0x0", "baseFeePerGas"),
    coinbase: raw.miner ?? `0x${"00".repeat(20)}`, prevRandao: raw.mixHash ?? raw.difficulty ?? `0x${"00".repeat(32)}`,
  };
}
