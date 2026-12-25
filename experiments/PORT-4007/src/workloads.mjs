import { keccak_256 } from "@noble/hashes/sha3";
import { compileFixtures } from "./compile.mjs";

const hex = (v, n = 64) => BigInt(v).toString(16).padStart(n, "0");
const bytes = (h) => Uint8Array.from(h.match(/../g) ?? [], (b) => parseInt(b, 16));
const keccak = (h) => Buffer.from(keccak_256(bytes(h))).toString("hex");
const mapSlot = (key, slot) => BigInt(`0x${keccak(hex(key) + hex(slot))}`);
const selector = (sig) => Buffer.from(keccak_256(new TextEncoder().encode(sig))).toString("hex").slice(0, 8);
const encode = (sig, ...words) => `0x${selector(sig)}${words.map((w) => hex(w)).join("")}`;
const IMPL = BigInt(`0x${keccak(Buffer.from("eip1967.proxy.implementation").toString("hex"))}`) - 1n;
const E18 = 10n ** 18n;

export const USER = `0x${"a1".repeat(20)}`;
const at = (kind, i = 0) => `0x${(0x1000000000n * BigInt(kind) + BigInt(i) + (0xc0den << 140n)).toString(16).padStart(40, "0")}`;

/** Deterministic chain state plus every measured call. No live chain data is used. */
export function buildWorld() {
  const code = compileFixtures();
  const accounts = {};
  const put = (address, runtime, storage = {}, extra = {}) => {
    const slots = {};
    for (const [k, v] of Object.entries(storage)) if (BigInt(v) !== 0n) slots[`0x${hex(k)}`] = `0x${hex(v)}`;
    accounts[address] = { code: runtime, balance: "0x0", nonce: 1, storage: slots, ...extra };
    return address;
  };
  accounts[USER] = { code: "0x", balance: `0x${(5n * E18).toString(16)}`, nonce: 9, storage: {} };

  const tokenImpl = put(at(1), code.Token);
  const router = at(2);
  const token = (i, { proxied, fee = 0n, bal = {}, allow = [] }) => {
    const s = { 0: BigInt(at(99)), 1: fee, 2: BigInt(at(98, i)) };
    for (const [who, n] of Object.entries(bal)) s[mapSlot(who, 3)] = n;
    for (const [a, b, n] of allow) s[mapSlot(b, mapSlot(a, 4))] = n;
    if (proxied) s[IMPL] = BigInt(tokenImpl);
    return put(at(3, i), proxied ? code.Proxy : code.Token, s);
  };

  // 40 wallet tokens, half behind EIP-1967 proxies.
  const wallet = Array.from({ length: 40 }, (_, i) => token(100 + i, { proxied: i % 2 === 0, bal: { [USER]: BigInt(i + 1) * E18 } }));
  const portfolio = put(at(4), code.Portfolio);

  // Four-token path across three pools; one fee-on-transfer token, two proxies.
  const path = [0, 1, 2, 3].map((i) => at(3, i));
  const poolAt = (i) => at(5, i);
  path.forEach((_, i) => {
    const bal = { [USER]: i === 0 ? 100n * E18 : 0n };
    if (i > 0) bal[poolAt(i - 1)] = 5000n * E18;
    if (i < 3) bal[poolAt(i)] = 5000n * E18;
    token(i, { proxied: i % 2 === 0, fee: i === 3 ? 30n : 0n, bal, allow: i === 0 ? [[USER, router, 100n * E18]] : [] });
  });
  const routes = {};
  for (let i = 0; i < 3; i++) {
    put(poolAt(i), code.Pool, { 0: path[i], 1: path[i + 1], 2: 5000n * E18, 3: 5000n * E18 });
    routes[mapSlot(path[i + 1], mapSlot(path[i], 0))] = BigInt(poolAt(i));
  }
  put(router, code.Router, routes);

  // Lender with 12 listed markets, 9 of them used by the borrower.
  const lender = at(6);
  const ls = { 0: 12n, [mapSlot(USER, 3)]: 123n * E18 };
  const listBase = BigInt(`0x${keccak(hex(0))}`);
  for (let i = 0; i < 12; i++) {
    const key = at(7, i), feed = put(at(8, i), code.PriceFeed, { 0: BigInt(100 + i) * E18, 1: 1_800_000_000n });
    const m = mapSlot(key, 1);
    ls[listBase + BigInt(i)] = BigInt(key);
    ls[m] = (7500n << 160n) | BigInt(key);
    ls[m + 1n] = BigInt(feed);
    ls[m + 2n] = E18 + BigInt(i) * 10n ** 15n;
    if (i % 4 !== 3) ls[mapSlot(key, mapSlot(USER, 2))] = BigInt(i + 1) * E18;
  }
  put(lender, code.Lender, ls);

  const adverse = at(9);
  const as = { 3: 51_000n, 4: 50_000n };
  for (let i = 0; i < 64; i++) as[mapSlot(i, 0)] = BigInt(i + 1);
  for (let i = 0; i < 40; i++) {
    as[mapSlot(i, 1)] = BigInt((i * 7) % 5);
    as[mapSlot(i, 2)] = BigInt(i * 11 + 1);
    as[mapSlot(i + 1_000_000, 2)] = BigInt(i * 13 + 5);
  }
  put(adverse, code.Adverse, as, { balance: "0x3e8" });

  const list = (sig, items, ...tail) => encode(sig, BigInt(32 * (1 + tail.length)), ...tail, BigInt(items.length), ...items);
  const call = (to, data, extra = {}) => ({ caller: USER, origin: USER, to, data, gas: 20_000_000n, ...extra });
  const transfer = encode("transfer(address,uint256)", at(77), 3n * E18);
  const calls = {
    // representative
    "proxy-transfer": call(wallet[4], transfer),
    "wallet-40-tokens": call(portfolio, list("balances(address[],address)", wallet, USER)),
    "swap-3-hops": call(router, list("swapPath(address[],uint256,uint256)", path, 2n * E18, 1n)),
    "lending-health": call(lender, encode("health(address)", USER)),
    // adverse
    "revert-short": call(wallet[4], encode("transfer(address,uint256)", at(77), 900n * E18)),
    "pointer-chase-24": call(adverse, encode("chase(uint256,uint256)", 0n, 24n)),
    "branches-24": call(adverse, encode("branches(uint256)", 24n)),
    "compute-heavy": call(adverse, encode("churn(uint256)", 20_000n)),
    "pay-new-account": call(adverse, encode("pay(address)", at(67))),
    "pay-old-account": call(adverse, encode("pay(address)", USER)),
    "empty-account": call(at(66), "0x"),
  };
  const representative = ["proxy-transfer", "wallet-40-tokens", "swap-3-hops", "lending-health"];
  return {
    accounts, calls, representative, code, tokenImpl, router, path, adverse,
    gapCall: call(adverse, encode("gap(uint256)", 12n)),
    gapSlots: { a: `0x${hex(3)}`, b: `0x${hex(4)}` },
    block: { number: 21_000_000, timestamp: 1_800_000_100 },
  };
}
