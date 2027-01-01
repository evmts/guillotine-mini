import { spawn } from "node:child_process";
import { createInterface } from "node:readline";

export async function startRpc() {
  const child = spawn(process.execPath, [new URL("./rpc-server.mjs", import.meta.url).pathname], { stdio: ["pipe", "pipe", "inherit"] });
  const line = await new Promise((ok, bad) => {
    createInterface({ input: child.stdout }).once("line", ok);
    child.once("exit", (c) => bad(new Error(`rpc server exited ${c}`)));
  });
  const url = `http://127.0.0.1:${JSON.parse(line).port}`;
  const control = async (body) => (await fetch(`${url}/control`, { method: "POST", body: JSON.stringify(body) })).json();
  return { url, reset: (cfg = {}) => control({ reset: cfg }), stats: () => control({}), stop: () => child.kill() };
}
const plain = (v) => JSON.stringify(v, (_, x) => (typeof x === "bigint" ? `${x}n` : x instanceof Uint8Array ? Buffer.from(x).toString("hex") : x));
/**
 * Everything a caller can observe, in comparable form. storageChanges is a set: the engine lists
 * it in insertion order, which already depends on the order state arrived in, so it is sorted.
 */
export const observable = (r) => plain([r.success, r.outputHex, r.gasUsed, r.gasRemaining, r.gasRefund, r.logs, r.storageChanges.map(plain).sort()]);
