import { expect, test } from "bun:test";
import { bytesToHex, decodeRevertBytes, toWordBytes } from "./abi.ts";

test("truncated Error(string) payloads never decode their absent string body", () => {
  const payload = new Uint8Array(100);
  payload.set([0x08, 0xc3, 0x79, 0xa0]);
  payload.set(toWordBytes(32), 4);
  payload.set(toWordBytes(32), 36);
  payload.fill(0x61, 68);
  for (let end = 4; end < payload.length; end++) {
    const truncated = payload.slice(0, end);
    const decoded = decodeRevertBytes(truncated);
    expect(decoded.kind).toBe("custom");
    expect(decoded.raw).toBe(bytesToHex(truncated));
  }
  expect(decodeRevertBytes(payload).kind).toBe("error");
});
