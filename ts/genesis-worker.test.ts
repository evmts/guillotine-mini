import { describe, expect, spyOn, test } from "bun:test";
import worker from "../cloudflare/genesis-worker.ts";

const registry =
  "https://raw.githubusercontent.com/ethereum-optimism/superchain-registry/main/superchain/extra/genesis";
const request = (path: string, init?: RequestInit) => new Request(`https://edge.invalid${path}`, {
  headers: { authorization: "private-header" },
  ...init,
});

async function dispatch(
  req: Request,
  status: number,
  outcome: string,
  chain: string | null,
  upstreamStatus: number | null,
) {
  using log = spyOn(console, "log").mockImplementation(() => {});
  const response = await worker.fetch(req);
  expect(response.status).toBe(status);
  // Assert the whole log, including argument count, so extra request or upstream data fails the test.
  expect(log.mock.calls).toEqual([[{
    event: "genesis.request",
    durationMs: expect.any(Number),
    chain,
    status,
    upstreamStatus,
    outcome,
  }]]);
  expect(log.mock.calls[0][0].durationMs).toBeGreaterThanOrEqual(0);
  return response;
}

describe("genesis proxy", () => {
  for (const [path, chain, network] of [
    ["/?private-query", "base", "mainnet"],
    ["/?chain=%20BASE_SEPOLIA%20", "base-sepolia", "sepolia"],
    ["/genesis/BaSe_SePoLiA/private-path?chain=base", "base-sepolia", "sepolia"],
  ]) {
    test(`streams ${path} with normalized headers and bounded telemetry`, async () => {
      const body = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("private-body"));
          controller.close();
        },
      });
      const source = new Response(body, { status: 206, headers: { etag: "private-etag" } });
      using upstream = spyOn(globalThis, "fetch").mockResolvedValue(source);
      const response = await dispatch(request(path), 200, "success", chain, 206);

      const url = `${registry}/${network}/base.json.zst`;
      expect(upstream).toHaveBeenCalledTimes(1);
      expect(upstream).toHaveBeenCalledWith(url, { cf: { cacheTtl: 86400 } });
      expect(response.headers.get("content-type")).toBe("application/zstd");
      expect(response.headers.get("cache-control")).toBe("public, max-age=86400");
      expect(response.headers.get("access-control-allow-origin")).toBe("*");
      expect(response.headers.get("x-genesis-chain")).toBe(chain);
      expect(response.headers.get("x-genesis-encoding")).toBe("zstd");
      expect(response.headers.get("x-genesis-source")).toBe(url);
      expect(response.headers.get("etag")).toBe("private-etag");
      expect(response.body).toBe(source.body);
      expect(source.bodyUsed).toBe(false);
      expect(await response.text()).toBe("private-body");
    });
  }

  test("local rejections omit untrusted inputs and skip the upstream", async () => {
    using upstream = spyOn(globalThis, "fetch").mockResolvedValue(new Response(null));
    const post = request("/genesis/base", { method: "POST", body: "private-body" });
    await dispatch(post, 405, "method_not_allowed", null, null);
    await dispatch(request("/genesis/private-chain"), 400, "unsupported_chain", null, null);
    await dispatch(request("/?chain=constructor"), 400, "unsupported_chain", null, null);
    expect(upstream).not.toHaveBeenCalled();
  });

  test("upstream HTTP, missing body and transport failures return the same generic 502", async () => {
    using upstream = spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(new Response("private-upstream-detail", { status: 503 }))
      .mockResolvedValueOnce(new Response(null, { status: 204 }))
      .mockRejectedValue(new Error("private-transport-detail"));
    for (const [outcome, status] of [
      ["upstream_error", 503],
      ["empty_body", 204],
      ["transport_error", null],
    ] as const) {
      const response = await dispatch(request("/genesis/base"), 502, outcome, "base", status);
      expect(await response.text()).toBe("Failed to fetch genesis");
    }
    expect(upstream).toHaveBeenCalledTimes(3);
  });

  test("a broken log sink cannot change responses", async () => {
    using upstream = spyOn(globalThis, "fetch").mockResolvedValue(new Response("genesis"));
    using log = spyOn(console, "log").mockImplementation(() => { throw new Error("sink unavailable"); });
    const response = await worker.fetch(request("/"));
    expect(response.status).toBe(200);
    expect(await response.text()).toBe("genesis");
    expect((await worker.fetch(request("/genesis/invalid"))).status).toBe(400);
    expect(log).toHaveBeenCalledTimes(2);
  });
});
