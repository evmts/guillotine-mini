import { expect, test } from "bun:test";
import { file, TOML } from "bun";

test("each module Worker keeps explicit events without raw invocation URLs or upstream traces", async () => {
  const config = TOML.parse(await file(new URL("../cloudflare/wrangler.toml", import.meta.url)).text());
  const observability = {
    enabled: true,
    redact_query_string: true,
    logs: { enabled: true, invocation_logs: false },
    traces: { enabled: false },
  };
  expect(config).toMatchObject({
    main: "evm-entry.ts",
    observability,
    env: { genesis: { main: "genesis-worker.ts", observability } },
  });
  // Wrangler rejects legacy service-worker WASM bindings on module entry points.
  expect(config).not.toHaveProperty("wasm_modules");
  expect(config).not.toHaveProperty("env.genesis.wasm_modules");
});
