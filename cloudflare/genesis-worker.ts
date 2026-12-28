const GENESIS_ZSTD_URLS = {
  "base": "https://raw.githubusercontent.com/ethereum-optimism/superchain-registry/main/superchain/extra/genesis/mainnet/base.json.zst",
  "base-sepolia": "https://raw.githubusercontent.com/ethereum-optimism/superchain-registry/main/superchain/extra/genesis/sepolia/base.json.zst",
};

type Chain = keyof typeof GENESIS_ZSTD_URLS;
type Outcome =
  | "method_not_allowed"
  | "unsupported_chain"
  | "transport_error"
  | "upstream_error"
  | "empty_body"
  | "success";

function isSupportedChain(chain: string): chain is Chain {
  return Object.hasOwn(GENESIS_ZSTD_URLS, chain);
}

function normalizeChain(value: string | null): string | null {
  if (!value) return null;
  return value.trim().toLowerCase().replace(/_/g, "-");
}

function chainFromPath(pathname: string): string | null {
  const parts = pathname.split("/").filter(Boolean);
  if (parts.length >= 2 && parts[0] === "genesis") {
    return normalizeChain(parts[1]);
  }
  return null;
}

export default {
  async fetch(request: Request): Promise<Response> {
    const started = performance.now();
    function complete(
      response: Response,
      outcome: Outcome,
      chain: Chain | null = null,
      upstreamStatus: number | null = null,
    ): Response {
      try {
        console.log({
          event: "genesis.request",
          durationMs: performance.now() - started,
          chain,
          status: response.status,
          upstreamStatus,
          outcome,
        });
      } catch {
        // Telemetry must never interrupt the response or its stream.
      }
      return response;
    }

    if (request.method !== "GET") {
      return complete(new Response("Method not allowed", { status: 405 }), "method_not_allowed");
    }

    const url = new URL(request.url);
    const chain = chainFromPath(url.pathname) ??
      normalizeChain(url.searchParams.get("chain")) ??
      "base";

    if (!isSupportedChain(chain)) {
      return complete(new Response(`Unsupported chain: ${chain}`, { status: 400 }), "unsupported_chain");
    }

    const upstream = GENESIS_ZSTD_URLS[chain];
    const init: RequestInit & { cf: { cacheTtl: number } } = { cf: { cacheTtl: 60 * 60 * 24 } };
    let upstreamResponse: Response;
    try {
      upstreamResponse = await fetch(upstream, init);
    } catch {
      return complete(new Response("Failed to fetch genesis", { status: 502 }), "transport_error", chain);
    }

    if (!upstreamResponse.ok || !upstreamResponse.body) {
      return complete(
        new Response("Failed to fetch genesis", { status: 502 }),
        upstreamResponse.ok ? "empty_body" : "upstream_error",
        chain,
        upstreamResponse.status,
      );
    }

    const headers = new Headers(upstreamResponse.headers);
    headers.set("content-type", "application/zstd");
    headers.set("cache-control", "public, max-age=86400");
    headers.set("access-control-allow-origin", "*");
    headers.set("x-genesis-chain", chain);
    headers.set("x-genesis-encoding", "zstd");
    headers.set("x-genesis-source", upstream);

    const response = new Response(upstreamResponse.body, { status: 200, headers });
    return complete(response, "success", chain, upstreamResponse.status);
  },
};
