#!/usr/bin/env node
import assert from "node:assert/strict";
import { parseDisassemblyMetrics, checkStaticBaseline } from "../../scripts/arch-profile.mjs";

const baseAsm = [
  "0000000100001000 <_Bytecode.isValidJumpDest>:",
  "100001000:\tldr x8, [x0, #0x8]",
  "100001004:\tcmp w1, w8",
  "100001008:\tb.hs 0x100001014",
  "10000100c:\tret",
];
const regressedAsm = [
  "0000000100001000 <_Bytecode.isValidJumpDest>:",
  "100001000:\tstp x29, x30, [sp, #-0x30]!",
  "100001004:\tstr x19, [sp, #0x10]",
  "100001008:\tstr x20, [sp, #0x18]",
  "10000100c:\tstr x21, [sp, #0x20]",
  "100001010:\tldr x8, [x0, #0x8]",
  "100001014:\tbr x8",
  "100001018:\tret",
];
const b = parseDisassemblyMetrics(baseAsm);
const c = parseDisassemblyMetrics(regressedAsm);
assert.equal(b.arch, "aarch64");
const regs = checkStaticBaseline(
  { total_code_bytes: c.symbols.reduce((s, x) => s + x.code_bytes, 0), symbols: c.symbols },
  { total_code_bytes: b.symbols.reduce((s, x) => s + x.code_bytes, 0), symbols: b.symbols },
  10
);
assert.equal(regs.length >= 2, true, "must detect I-cache growth, spill increase, and indirect branch increase");
