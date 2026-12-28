import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const dir = path.dirname(fileURLToPath(import.meta.url));
const lines = fs.readFileSync(path.join(dir, "suite.jsonl"), "utf8").trim().split("\n").filter(Boolean);
if (!lines.length) throw new Error("empty eval suite");
const ids = new Set();
export const cases = [];
for (const [idx, ln] of lines.entries()) {
  const rec = JSON.parse(ln);
  for (const k of ["id", "category", "prompt", "checker"]) {
    if (typeof rec[k] !== "string" || !rec[k].trim()) {
      console.error(`line ${idx + 1}: missing ${k}`);
      process.exit(1);
    }
  }
  if (ids.has(rec.id)) {
    console.error(`duplicate id: ${rec.id}`);
    process.exit(1);
  }
  ids.add(rec.id);
  const cp = path.join(dir, rec.checker);
  if (!fs.statSync(cp, { throwIfNoEntry: false })?.isFile()) {
    console.error(`missing checker: ${rec.checker}`);
    process.exit(1);
  }
  cases.push(rec);
}
