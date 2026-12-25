import fs from "node:fs";
import { createRequire } from "node:module";
import { Engine } from "../src/index.ts";

export const WASM_PATH = createRequire(import.meta.url).resolve("@tevm/guillotine-mini/wasm");
export const newEngine = (): Promise<Engine> => Engine.create(fs.readFileSync(WASM_PATH));
