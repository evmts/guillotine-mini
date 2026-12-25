import { test } from "node:test";
import assert from "node:assert/strict";
import { writeRoot, type Scenario } from "../src/host.ts";
test("edits beyond calldata preserve offsets and reject oversized values", () => {
  const input = { data: "0x1234" } as Scenario;
  const field = { kind: "calldata" as const, start: 5, len: 1 };
  assert.equal(writeRoot(input, field, 255n).data, "0x1234000000ff");
  assert.throws(() => writeRoot(input, field, 256n), RangeError);
});
