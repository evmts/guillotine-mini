import { test } from "node:test";
import assert from "node:assert/strict";
import { pinState, RpcClient } from "../src/rpc.mjs";
test("explicit earlier block reads preserve hash without moving the pin", async () => {
  const client = { single: async (_, [tag]) => ({ number: tag, timestamp: "0x1", hash: "h" + tag }) };
  const state = await pinState(client, 2n);
  assert.equal((await state.provider().getBlockByNumber("0x1")).hash, "h0x1");
  assert.equal((await state.provider().getBlockByNumber("latest")).number, 2n);
});
test("malformed batches fall back to singles without trusting partial results", async () => {
  for (const bad of [[null], [], [{ id: 1, result: false }, { id: 1, result: false }]]) {
    const rpc = new RpcClient("");
    rpc.post = async body => Array.isArray(body) ? bad : { result: body.method };
    assert.deepEqual(await rpc.many([["a", []], ["b", []]]), ["a", "b"]);
  }
  assert.throws(() => new RpcClient("", { maxBatch: 0 }), RangeError);
});
