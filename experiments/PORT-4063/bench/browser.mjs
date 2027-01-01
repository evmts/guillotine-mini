/**
 * Same call, same mock RPC, same WASM, headless Chromium: today's playground against the prototype.
 * Start demo/serve.ts with PLAYGROUND_ENTRY first. PLAYWRIGHT is a folder that contains the package.
 */
import { createRequire } from "node:module";
const { chromium } = createRequire(`${process.env.PLAYWRIGHT ?? process.cwd()}/`)("playwright");
const base = process.env.BASE ?? "http://127.0.0.1:4063";
const repeat = Number(process.env.REPEAT ?? 3);
const jobs = await (await fetch(`${base}/jobs.json`)).json();
const LIMIT = 90_000;
const paint = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

async function today(page, id) {
  const { call, rpc } = jobs[id].job;
  await page.goto(`${base}/playground`);
  await page.waitForSelector(".wp-summary-badges");
  await page.getByRole("button", { name: "RPC Tx Replay (Async FFI)" }).click();
  const fields = { "JSON-RPC URL (CORS-enabled)": base + rpc, "Gas Limit": call.gas, "Caller (from)": call.caller, "Target Contract (to)": call.to, "Calldata (hex)": call.data };
  for (const [label, value] of Object.entries(fields)) await page.getByLabel(label).fill(value);
  const shown = await page.evaluate(async ({ limit }) => {
    const old = document.querySelector(".wp-summary-badges").textContent;
    const t0 = performance.now();
    [...document.querySelectorAll("button")].find((b) => b.textContent === "Replay via Async FFI").click();
    for (;;) {
      await new Promise((r) => setTimeout(r, 5));
      const error = document.querySelector(".wp-controls .gm-note--error");
      const badges = document.querySelector(".wp-summary-badges")?.textContent;
      const busy = [...document.querySelectorAll("button")].some((b) => b.textContent === "Executing…");
      if (error) return { ms: performance.now() - t0, error: error.textContent };
      if (!busy && badges !== old) return { ms: performance.now() - t0, rows: document.querySelectorAll(".wp-step-row").length };
      if (performance.now() - t0 > limit) return { ms: limit, error: "no result in time" };
    }
  }, { limit: LIMIT });
  if (shown.error) return shown;
  const step = await page.evaluate(async (wait) => {
    const settle = new Function(`return (${wait})()`);
    const t0 = performance.now();
    document.querySelector('button[title="Last step"]').click();
    await settle();
    return performance.now() - t0;
  }, paint.toString());
  return { ...shown, step, answer: await page.evaluate(() => document.querySelector(".wp-revert-box")?.textContent ?? "") };
}

async function prototype(page, id) {
  await page.goto(`${base}/?job=${id}`);
  await page.waitForFunction(() => document.body.dataset.done, null, { timeout: LIMIT });
  // A second run excludes page start-up, as the playground numbers do.
  await page.getByRole("button", { name: "Explain" }).click();
  await page.waitForFunction(() => document.body.dataset.done, null, { timeout: LIMIT });
  const shown = await page.evaluate(() => ({
    ms: Number(document.body.dataset.done), rows: document.querySelectorAll(".row").length,
    answer: `${document.getElementById("verdict").textContent}: ${[...document.querySelectorAll("#flips tr:first-child td")].slice(1, 4).map((c) => c.textContent).join(" | ")}`,
  }));
  if (shown.rows === 0) return shown;
  await page.evaluate(() => { document.body.dataset.t0 = String(performance.now()); [...document.querySelectorAll(".row")].at(-1).click(); });
  await page.waitForFunction(() => document.getElementById("state").dataset.step);
  const step = await page.evaluate(() => performance.now() - Number(document.body.dataset.t0));
  return { ...shown, step };
}

const browser = await chromium.launch({ args: ["--js-flags=--expose-gc"] });
for (const id of (process.env.JOBS ?? "deadline,both,hidden,short,huge").split(",")) {
  for (const [name, run] of [["today", today], ["prototype", prototype]]) {
    const results = [];
    for (let i = 0; i < repeat; i++) {
      const page = await browser.newPage();
      try { results.push(await run(page, id)); }
      catch (error) { results.push({ ms: Infinity, error: String(error).split("\n")[0].slice(0, 120) }); }
      await page.close().catch(() => {});
    }
    results.sort((a, b) => a.ms - b.ms);
    const mid = results[results.length >> 1];
    console.log(JSON.stringify({ id, name, ms: results.map((r) => Math.round(r.ms)), rows: mid.rows, stepMs: mid.step && Math.round(mid.step), error: mid.error, answer: mid.answer }));
  }
}
await browser.close();
