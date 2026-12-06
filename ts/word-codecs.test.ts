import { expect, test } from "bun:test";
import { bytesToBigInt, encodeU64Be, toWordBytes } from "./abi.ts";

test("word and nonce codecs agree with big-endian encoding at each bit position", () => {
  for (let bit = 0; bit < 256; bit++) {
    const value = 1n << BigInt(bit);
    const bytes = toWordBytes(value);
    expect(bytes[31 - Math.floor(bit / 8)]).toBe(1 << (bit % 8));
    expect(bytesToBigInt(bytes)).toBe(value);
    if (bit < 64) expect(encodeU64Be(value)).toEqual(bytes.slice(24));
    else expect(() => encodeU64Be(value)).toThrow();
  }
  expect(() => toWordBytes(1n << 256n)).toThrow();
});
