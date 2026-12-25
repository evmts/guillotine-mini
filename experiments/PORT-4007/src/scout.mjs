/**
 * Scout: an EVM that keeps running through state it does not have yet.
 *
 * A normal forked EVM stops at the first missing slot. The scout pushes an UNKNOWN word,
 * records the miss, and carries on. Unknown-ness propagates through arithmetic, memory,
 * calldata and return data; an unknown branch condition explores both arms. One pass
 * therefore reports every read whose address does not depend on a missing value, so the
 * number of fetch rounds follows the depth of the data dependencies, not the read count.
 *
 * The result is only a list of reads worth fetching. It is never used as an execution
 * result: a wrong guess here costs an extra fetched item, not a wrong answer.
 * Deliberate approximations: gas is not metered, balances ignore in-flight transfers,
 * CREATE yields UNKNOWN, and precompiles other than identity yield UNKNOWN.
 */
import { keccak_256 } from "@noble/hashes/sha3";

const U = null; // the UNKNOWN word
const M = (1n << 256n) - 1n;
const TOP = 1n << 255n;
const MAX_MEM = 1 << 20;
const signed = (x) => (x & TOP ? x - (1n << 256n) : x);
const EMPTY = { data: new Uint8Array(0), unk: new Uint8Array(0) };

export const addrKey = (v) => (v & ((1n << 160n) - 1n)).toString(16).padStart(40, "0");
export const wordKey = (v) => v.toString(16).padStart(64, "0");
const toBig = (b) => {
  let s = "0x0";
  for (let i = 0; i < b.length; i++) s += HEX[b[i]];
  return BigInt(s);
};
const HEX = Array.from({ length: 256 }, (_, i) => i.toString(16).padStart(2, "0"));

/** Everything known about the remote state at one block. */
export class KnownState {
  storage = new Map(); // `${addr}${slot}` -> bigint
  code = new Map(); // addr -> Uint8Array
  balance = new Map();
  nonce = new Map();
}

const analysis = new WeakMap();
function jumpdests(code) {
  let set = analysis.get(code);
  if (!set) {
    set = new Uint8Array(code.length);
    for (let pc = 0; pc < code.length; pc++) {
      const op = code[pc];
      if (op === 0x5b) set[pc] = 1;
      else if (op >= 0x60 && op <= 0x7f) pc += op - 0x5f;
    }
    analysis.set(code, set);
  }
  return set;
}
/** Does straight-line code from pc end in REVERT/INVALID? Follows PUSH+JUMP pairs. */
function endsInRevert(code, pc) {
  let last = -1;
  for (let n = 0; n < 48 && pc < code.length; n++) {
    const op = code[pc];
    if (op === 0xfd || op === 0xfe) return true;
    if (op === 0x00 || op === 0xf3 || op === 0x57 || op === 0xff) return false;
    if (op === 0x56) {
      if (last < 0) return false;
      pc = last;
      last = -1;
      continue;
    }
    last = -1;
    if (op >= 0x60 && op <= 0x7f) {
      const len = op - 0x5f;
      if (len <= 3) for (let i = 1, v = 0; i <= len; i++) last = v = (v << 8) | code[pc + i];
      pc += len;
    }
    pc++;
  }
  return false;
}

class Frame {
  constructor(init) {
    this.pc = 0;
    this.stack = [];
    this.mem = new Uint8Array(512);
    this.unk = new Uint8Array(512); // 1 = this byte is unknown
    this.msize = 0;
    this.ret = EMPTY; // last call's return data
    Object.assign(this, init);
  }
  clone() {
    const f = Object.assign(Object.create(Frame.prototype), this);
    f.stack = this.stack.slice();
    f.mem = this.mem.slice();
    f.unk = this.unk.slice();
    return f;
  }
  /** Make [off, off+len) addressable. False when the range is unknown or absurd. */
  touch(off, len) {
    if (off === U || len === U) return false;
    if (len === 0n) return true;
    const end = off + len;
    if (end > MAX_MEM) return false;
    const e = Number(end);
    if (e > this.mem.length) {
      let cap = this.mem.length;
      while (cap < e) cap *= 2;
      const m = new Uint8Array(cap), u = new Uint8Array(cap);
      m.set(this.mem); u.set(this.unk);
      this.mem = m; this.unk = u;
    }
    if (e > this.msize) this.msize = (e + 31) & ~31;
    return true;
  }
  slice(off, len) {
    if (len === 0n) return EMPTY;
    const o = Number(off), e = Number(off + len);
    return { data: this.mem.slice(o, e), unk: this.unk.slice(o, e) };
  }
  /** Copy src[from..] into memory; bytes past the end of src are known zeroes. */
  copyIn(dst, src, from, len) {
    const d = Number(dst), n = Number(len);
    if (n === 0) return;
    if (from === U) { this.mem.fill(0, d, d + n); this.unk.fill(1, d, d + n); return; }
    const f = from > BigInt(src.data.length) ? src.data.length : Number(from);
    const part = Math.min(n, src.data.length - f);
    this.mem.set(src.data.subarray(f, f + part), d);
    this.unk.set(src.unk.subarray(f, f + part), d);
    this.mem.fill(0, d + part, d + n);
    this.unk.fill(0, d + part, d + n);
  }
  load(off) {
    const o = Number(off);
    for (let i = o; i < o + 32; i++) if (this.unk[i]) return U;
    return toBig(this.mem.subarray(o, o + 32));
  }
  store(off, v) {
    const o = Number(off);
    if (v === U) { this.mem.fill(0, o, o + 32); this.unk.fill(1, o, o + 32); return; }
    const h = wordKey(v);
    for (let i = 0; i < 32; i++) this.mem[o + i] = parseInt(h.substr(i * 2, 2), 16);
    this.unk.fill(0, o, o + 32);
  }
}

/** Copy-on-write journal: calls and forks add a layer, reverts drop back to an older one. */
class Layer {
  constructor(parent) {
    this.parent = parent;
    this.map = new Map();
    this.depth = parent ? parent.depth + 1 : 0;
    if (this.depth > 24) {
      const chain = [];
      for (let l = parent; l; l = l.parent) chain.push(l.map);
      for (const m of chain.reverse()) for (const [k, v] of m) this.map.set(k, v);
      this.parent = null;
      this.depth = 0;
    }
  }
  get(key) {
    for (let l = this; l; l = l.parent) if (l.map.has(key)) return l.map.get(key);
    return undefined;
  }
}

const allKnown = (b) => { for (let i = 0; i < b.unk.length; i++) if (b.unk[i]) return false; return true; };
const known = (data) => ({ data, unk: new Uint8Array(data.length) });
const unknownBytes = (n) => ({ data: new Uint8Array(n), unk: new Uint8Array(n).fill(1) });
function powmod(b, e) {
  let r = 1n;
  for (b &= M; e; e >>= 1n) { if (e & 1n) r = (r * b) & M; b = (b * b) & M; }
  return r;
}

const DEFAULTS = {
  // Step budgets, not time budgets: a busy or slow machine must not change what is fetched.
  maxSteps: 2_000_000, // whole pass, all paths
  maxIdleSteps: 50_000, // steps without a new miss; bounds the overhead on compute-heavy calls
  maxMs: 500, // backstop only
  maxPathsPerSite: 6, // extra arms explored per JUMPI site
  loopFollow: 4, // times one path follows the same unknown non-revert branch the same way
  maxMisses: 400,
};

/**
 * Run one pass. `env` = { to, caller, origin, value, data, bytecode?, gasPrice, block }.
 * Returns { misses, steps, lastFind, paths, truncated }, misses being [{kind, address, slot?}].
 */
export function scout(state, env, options = {}) {
  const opt = { ...DEFAULTS, ...options };
  const misses = new Map();
  const deadline = performance.now() + opt.maxMs;
  let lastFind = 0; // step count at the latest new miss
  const siteForks = new Map();
  let steps = 0, paths = 0, truncated = false;

  const miss = (kind, address, slot) => {
    const key = `${kind}${address}${slot ?? ""}`;
    if (!misses.has(key) && misses.size < opt.maxMisses) {
      misses.set(key, slot === undefined ? { kind, address } : { kind, address, slot });
      lastFind = steps;
    }
    return U;
  };
  const codeOf = (a) => state.code.get(a) ?? miss("code", a);
  const sload = (layer, a, slot) => {
    const key = a + wordKey(slot);
    const own = layer.get(key);
    if (own !== undefined) return own;
    const v = state.storage.get(key);
    return v !== undefined ? v : miss("storage", a, wordKey(slot));
  };

  const rootAddr = addrKey(env.to);
  const rootCode = env.bytecode?.length ? env.bytecode : codeOf(rootAddr);
  if (rootCode === U || rootCode.length === 0) return { misses: [...misses.values()], steps, lastFind, paths, truncated };
  const work = [{
    frames: [new Frame({ code: rootCode, jd: jumpdests(rootCode), self: env.to, caller: env.caller, value: env.value, input: known(env.data), isStatic: false, undo: null, outOff: 0n, outLen: 0n })],
    layer: new Layer(null),
    seen: new Map(),
  }];

  while (work.length) {
    paths++;
    if (!runPath(work.pop())) { truncated = true; break; }
  }
  return { misses: [...misses.values()], steps, lastFind, paths, truncated };

  /** Pop the top frame; returns false when the whole path is finished. */
  function finish(path, ok, out) {
    const done = path.frames.pop();
    const f = path.frames[path.frames.length - 1];
    if (!f) return false;
    path.layer = ok ? path.layer : new Layer(done.undo);
    deliver(f, ok ? 1n : 0n, out, done.outOff, done.outLen);
    return true;
  }
  function deliver(f, ok, out, off, len) {
    f.ret = out;
    const n = Math.min(Number(len), out.data.length);
    if (n) f.copyIn(off, out, 0n, BigInt(n));
    f.stack.push(ok);
  }

  function call(path, f, op) {
    const s = f.stack;
    s.pop(); // gas
    const target = s.pop();
    const value = op === 0xf1 || op === 0xf2 ? s.pop() : 0n;
    const inOff = s.pop(), inLen = s.pop(), outOff = s.pop(), outLen = s.pop();
    if (!f.touch(inOff, inLen) || !f.touch(outOff, outLen)) return false;
    // Unknown callee: assume it returns what the caller made room for, or one word.
    const blind = () => (deliver(f, U, unknownBytes(outLen > 0n ? Number(outLen) : 32), outOff, outLen), true);
    if (target === U) return blind();
    const a = addrKey(target), id = BigInt(`0x${a}`);
    const input = f.slice(inOff, inLen);
    if (id === 4n) return deliver(f, 1n, input, outOff, outLen), true;
    if ((id > 0n && id <= 0x11n) || id === 0x100n) return blind();
    const code = codeOf(a);
    if (code === U) return blind();
    if (code.length === 0) return deliver(f, 1n, EMPTY, outOff, outLen), true;
    if (path.frames.length >= 1024) return deliver(f, 0n, EMPTY, outOff, outLen), true;
    const inherit = op === 0xf4, sameSelf = inherit || op === 0xf2;
    const undo = path.layer;
    path.layer = new Layer(undo);
    path.frames.push(new Frame({
      code, jd: jumpdests(code), self: sameSelf ? f.self : id, caller: inherit ? f.caller : f.self,
      value: inherit ? f.value : value, input, isStatic: f.isStatic || op === 0xfa, undo, outOff, outLen,
    }));
    return true;
  }

  /** Unknown condition: queue the less promising arm, continue on the other. */
  function fork(path, f, dest) {
    const jumpOk = dest !== U && dest < f.jd.length && f.jd[Number(dest)] === 1;
    if (!jumpOk) return; // only the fallthrough is explorable
    const site = `${path.frames.length}:${addrKey(f.self)}:${f.code.length}:${f.pc}`;
    const target = Number(dest);
    const fallDies = endsInRevert(f.code, f.pc), jumpDies = endsInRevert(f.code, target);
    let takeJump = fallDies && !jumpDies;
    if (!fallDies && !jumpDies) {
      const n = path.seen.get(site) ?? 0;
      path.seen.set(site, n + 1);
      if (n >= opt.loopFollow) takeJump = true;
    }
    const used = siteForks.get(site) ?? 0;
    // A dying arm is worth one look: a parent may catch the revert and read more.
    if (used < (fallDies !== jumpDies ? 1 : opt.maxPathsPerSite)) {
      siteForks.set(site, used + 1);
      const frozen = path.layer;
      const other = { frames: path.frames.map((x) => x.clone()), layer: new Layer(frozen), seen: new Map(path.seen) };
      path.layer = new Layer(frozen);
      if (!takeJump) other.frames[other.frames.length - 1].pc = target;
      work.push(other);
    }
    if (takeJump) f.pc = target;
  }

  /** Execute until the path ends. False only when the pass budget is exhausted. */
  function runPath(path) {
    for (;;) {
      const f = path.frames[path.frames.length - 1];
      const s = f.stack;
      if (++steps > opt.maxSteps || misses.size >= opt.maxMisses) return false;
      if (steps - lastFind > opt.maxIdleSteps) return false;
      if ((steps & 1023) === 0 && performance.now() > deadline) return false;
      const op = f.pc < f.code.length ? f.code[f.pc] : 0;
      f.pc++;

      if (op >= 0x5f && op <= 0x7f) {
        const n = op - 0x5f;
        let v = 0n;
        if (n > 0 && n <= 4) { let x = 0; for (let i = 0; i < n; i++) x = x * 256 + (f.code[f.pc + i] ?? 0); v = BigInt(x); }
        else if (n) { const b = new Uint8Array(n); b.set(f.code.subarray(f.pc, f.pc + n)); v = toBig(b); }
        s.push(v); f.pc += n;
        continue;
      }
      if (op >= 0x80 && op <= 0x8f) {
        const i = s.length - (op - 0x7f);
        if (i < 0) { if (!finish(path, false, EMPTY)) return true; continue; }
        s.push(s[i]);
        continue;
      }
      if (op >= 0x90 && op <= 0x9f) {
        const top = s.length - 1, i = top - (op - 0x8f);
        if (i < 0) { if (!finish(path, false, EMPTY)) return true; continue; }
        const t = s[top]; s[top] = s[i]; s[i] = t;
        continue;
      }
      if (s.length < (NEEDS[op] ?? 0) || s.length > 1024) { if (!finish(path, false, EMPTY)) return true; continue; }

      if ((op >= 0x01 && op <= 0x1e)) {
        const r = alu(op, s);
        if (r === undefined) { if (!finish(path, false, EMPTY)) return true; continue; }
        s.push(r);
        continue;
      }
      let alive = true; // false = this path cannot be followed further
      switch (op) {
        case 0x00: if (!finish(path, true, EMPTY)) return true; break;
        case 0x20: {
          const o = s.pop(), n = s.pop();
          if (!f.touch(o, n)) { s.push(U); break; }
          const b = f.slice(o, n);
          s.push(allKnown(b) ? toBig(keccak_256(b.data)) : U);
          break;
        }
        case 0x30: s.push(f.self); break;
        case 0x31: { const a = s.pop(); if (a === U) { s.push(U); break; } const k = addrKey(a); s.push(state.balance.get(k) ?? miss("balance", k)); break; }
        case 0x32: s.push(env.origin); break;
        case 0x33: s.push(f.caller); break;
        case 0x34: s.push(f.value); break;
        case 0x35: {
          const o = s.pop();
          if (o === U) { s.push(U); break; }
          if (o >= f.input.data.length) { s.push(0n); break; }
          const b = new Uint8Array(32), i = Number(o);
          let ok = true;
          for (let j = 0; j < 32 && i + j < f.input.data.length; j++) { if (f.input.unk[i + j]) { ok = false; break; } b[j] = f.input.data[i + j]; }
          s.push(ok ? toBig(b) : U);
          break;
        }
        case 0x36: s.push(BigInt(f.input.data.length)); break;
        case 0x37: case 0x39: case 0x3e: {
          const d = s.pop(), o = s.pop(), n = s.pop();
          if (!f.touch(d, n)) { alive = false; break; }
          f.copyIn(d, op === 0x37 ? f.input : op === 0x39 ? known(f.code) : f.ret, o, n);
          break;
        }
        case 0x38: s.push(BigInt(f.code.length)); break;
        case 0x3a: s.push(env.gasPrice); break;
        case 0x3b: { const a = s.pop(); if (a === U) { s.push(U); break; } const c = codeOf(addrKey(a)); s.push(c === U ? U : BigInt(c.length)); break; }
        case 0x3c: {
          const a = s.pop(), d = s.pop(), o = s.pop(), n = s.pop();
          if (!f.touch(d, n)) { alive = false; break; }
          const c = a === U ? U : codeOf(addrKey(a));
          if (c === U) f.copyIn(d, EMPTY, U, n); else f.copyIn(d, known(c), o, n);
          break;
        }
        case 0x3d: s.push(BigInt(f.ret.data.length)); break;
        case 0x3f: { const a = s.pop(); if (a === U) { s.push(U); break; } const c = codeOf(addrKey(a)); s.push(c === U || c.length === 0 ? U : toBig(keccak_256(c))); break; }
        case 0x40: case 0x49: s.pop(); s.push(U); break;
        case 0x41: s.push(env.block.coinbase); break;
        case 0x42: s.push(env.block.timestamp); break;
        case 0x43: s.push(env.block.number); break;
        case 0x44: s.push(env.block.prevRandao); break;
        case 0x45: s.push(env.block.gasLimit); break;
        case 0x46: s.push(env.block.chainId); break;
        case 0x47: { const k = addrKey(f.self); s.push(state.balance.get(k) ?? miss("balance", k)); break; }
        case 0x48: s.push(env.block.baseFee); break;
        case 0x4a: s.push(env.block.blobBaseFee); break;
        case 0x50: s.pop(); break;
        case 0x51: { const o = s.pop(); s.push(f.touch(o, 32n) ? f.load(o) : U); break; }
        case 0x52: { const o = s.pop(), v = s.pop(); if (f.touch(o, 32n)) f.store(o, v); else alive = false; break; }
        case 0x53: {
          const o = s.pop(), v = s.pop();
          if (!f.touch(o, 1n)) { alive = false; break; }
          f.mem[Number(o)] = v === U ? 0 : Number(v & 255n); f.unk[Number(o)] = v === U ? 1 : 0;
          break;
        }
        case 0x54: { const k = s.pop(); s.push(k === U ? U : sload(path.layer, addrKey(f.self), k)); break; }
        case 0x55: {
          const k = s.pop(), v = s.pop();
          if (f.isStatic) { if (!finish(path, false, EMPTY)) return true; break; }
          // SSTORE pricing reads the current value, so the real run will want this slot.
          if (k !== U) { const a = addrKey(f.self); sload(path.layer, a, k); path.layer.map.set(a + wordKey(k), v); }
          break;
        }
        case 0x56: { const d = s.pop(); if (d === U || d >= f.jd.length) { alive = false; break; } if (!f.jd[Number(d)]) { if (!finish(path, false, EMPTY)) return true; break; } f.pc = Number(d); break; }
        case 0x57: {
          const d = s.pop(), c = s.pop();
          if (c === U) { fork(path, f, d); break; }
          if (c === 0n) break;
          if (d === U || d >= f.jd.length) { alive = false; break; }
          if (!f.jd[Number(d)]) { if (!finish(path, false, EMPTY)) return true; break; }
          f.pc = Number(d);
          break;
        }
        case 0x58: s.push(BigInt(f.pc - 1)); break;
        case 0x59: s.push(BigInt(f.msize)); break;
        case 0x5a: s.push(U); break; // gas is not metered
        case 0x5b: break;
        case 0x5c: { const k = s.pop(); s.push(k === U ? U : path.layer.get(`t${addrKey(f.self)}${wordKey(k)}`) ?? 0n); break; }
        case 0x5d: { const k = s.pop(), v = s.pop(); if (k !== U) path.layer.map.set(`t${addrKey(f.self)}${wordKey(k)}`, v); break; }
        case 0x5e: {
          const d = s.pop(), o = s.pop(), n = s.pop();
          if (!f.touch(d, n) || !f.touch(o, n)) { alive = false; break; }
          const b = f.slice(o, n);
          f.copyIn(d, b, 0n, n);
          break;
        }
        case 0xa0: case 0xa1: case 0xa2: case 0xa3: case 0xa4: s.length -= op - 0xa0 + 2; break;
        case 0xf0: case 0xf5: s.length -= op === 0xf0 ? 3 : 4; s.push(U); f.ret = EMPTY; break;
        case 0xf1: case 0xf2: case 0xf4: case 0xfa: alive = call(path, f, op); break;
        case 0xf3: case 0xfd: {
          const o = s.pop(), n = s.pop();
          if (!f.touch(o, n)) { alive = false; break; }
          if (!finish(path, op === 0xf3, f.slice(o, n))) return true;
          break;
        }
        case 0xff: { s.pop(); if (!finish(path, true, EMPTY)) return true; break; }
        default: if (!finish(path, false, EMPTY)) return true;
      }
      if (!alive) return true;
    }
  }
}

const NEEDS = { 0x15: 1, 0x19: 1, 0x1e: 1, 0x08: 3, 0x09: 3, 0x20: 2, 0x31: 1, 0x35: 1, 0x37: 3, 0x39: 3, 0x3b: 1, 0x3c: 4, 0x3e: 3, 0x3f: 1, 0x40: 1, 0x49: 1, 0x50: 1, 0x51: 1, 0x52: 2, 0x53: 2, 0x54: 1, 0x55: 2, 0x56: 1, 0x57: 2, 0x5c: 1, 0x5d: 2, 0x5e: 3, 0xa0: 2, 0xa1: 3, 0xa2: 4, 0xa3: 5, 0xa4: 6, 0xf0: 3, 0xf1: 7, 0xf2: 7, 0xf3: 2, 0xf4: 6, 0xf5: 4, 0xfa: 6, 0xfd: 2, 0xff: 1 };
for (const op of [1, 2, 3, 4, 5, 6, 7, 0x0a, 0x0b, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17, 0x18, 0x1a, 0x1b, 0x1c, 0x1d]) NEEDS[op] = 2;

/** Arithmetic with unknown operands; undefined = invalid opcode. */
export function alu(op, s) {
  const a = s.pop();
  if (op === 0x15) return a === U ? U : a === 0n ? 1n : 0n;
  if (op === 0x19) return a === U ? U : M ^ a;
  if (op === 0x1e) return a === U ? U : a === 0n ? 256n : BigInt(256 - a.toString(2).length);
  const b = s.pop();
  if (op === 0x08 || op === 0x09) {
    const n = s.pop();
    if (n === 0n) return 0n;
    if (a === U || b === U || n === U) return U;
    return op === 0x08 ? (a + b) % n : (a * b) % n;
  }
  if (a === U || b === U) {
    // Multiplying or masking by zero is zero whatever the other side turns out to be.
    if ((op === 0x02 || op === 0x16) && (a === 0n || b === 0n)) return 0n;
    return NEEDS[op] === 2 ? U : undefined;
  }
  switch (op) {
    case 0x01: return (a + b) & M;
    case 0x02: return (a * b) & M;
    case 0x03: return (a - b) & M;
    case 0x04: return b === 0n ? 0n : a / b;
    case 0x05: return b === 0n ? 0n : BigInt.asUintN(256, signed(a) / signed(b));
    case 0x06: return b === 0n ? 0n : a % b;
    case 0x07: return b === 0n ? 0n : BigInt.asUintN(256, signed(a) % signed(b));
    case 0x0a: return powmod(a, b);
    case 0x0b: return a > 30n ? b : BigInt.asUintN(256, BigInt.asIntN(Number(a) * 8 + 8, b));
    case 0x10: return a < b ? 1n : 0n;
    case 0x11: return a > b ? 1n : 0n;
    case 0x12: return signed(a) < signed(b) ? 1n : 0n;
    case 0x13: return signed(a) > signed(b) ? 1n : 0n;
    case 0x14: return a === b ? 1n : 0n;
    case 0x16: return a & b;
    case 0x17: return a | b;
    case 0x18: return a ^ b;
    case 0x1a: return a > 31n ? 0n : (b >> (8n * (31n - a))) & 255n;
    case 0x1b: return a > 255n ? 0n : (b << a) & M;
    case 0x1c: return a > 255n ? 0n : b >> a;
    case 0x1d: return BigInt.asUintN(256, signed(b) >> (a > 255n ? 255n : a));
    default: return undefined;
  }
}
