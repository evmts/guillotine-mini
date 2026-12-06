import { expect, test } from "bun:test";
import { createCachedStateProvider, type StateProvider } from "./fork.ts";

test("balance cache separates block tags and retries fetches after failure", async () => {
  let calls = 0;
  const provider: StateProvider = {
    async getBalance() {
      if (++calls === 1) throw new Error("unavailable");
      return BigInt(calls);
    },
    async getCode() { return new Uint8Array(); },
    async getStorageAt() { return "0x"; },
    async getTransactionCount() { return 0n; },
  };
  const cache = createCachedStateProvider(provider);
  await expect(cache.getBalance("0xAB", "0x1")).rejects.toThrow("unavailable");
  expect(await cache.getBalance("0xab", "0x1")).toBe(2n);
  expect(await cache.getBalance("0xAB", "0x1")).toBe(2n);
  expect(await cache.getBalance("0xAB", "0x2")).toBe(3n);
  cache.clearCache();
  expect(await cache.getBalance("0xab", "0x1")).toBe(4n);
});
