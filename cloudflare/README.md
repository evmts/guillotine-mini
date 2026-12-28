# Cloudflare Edge Workers (`guillotine-mini`)

This directory contains two Cloudflare Workers:

1. **Edge EVM JSON-RPC Worker (`evm-entry.ts`, default target)** — executes
   Ethereum EVM bytecode directly inside Cloudflare Workers using
   `@tevm/guillotine-mini`, `guillotine_mini_core.wasm`, modular precompile WASM
   reactors, and lazy upstream JSON-RPC state injection (`evm_call_ffi` /
   `evm_continue_ffi`).
2. **Genesis Proxy Worker (`genesis-worker.ts`, `--env genesis`)** — proxies
   zstd-compressed OP Superchain genesis files (`GET /genesis/base`,
   `GET /genesis/base-sepolia`).

## Supported Edge EVM JSON-RPC Methods

- `eth_call` — stateless or forked execution with decoded Solidity revert errors
- `eth_estimateGas` — lowest gas limit that succeeds (within 1.5%), including calldata,
  access list and EIP-7623 floor costs
- `eth_createAccessList` — EIP-2930 access list generation
- `debug_traceCall` — EIP-3155 `structLogs`, Geth `callTracer`, and `flamegraph`. Other
  tracers return `-32602`
- `eth_chainId` & `web3_clientVersion`
- `GET /health` — process liveness and the supported method list
- `GET /readyz` — WASM configuration presence (200 or 503)

Contract creation (a call without `to`) is not supported and returns `-32602`.

## Build WASM & Run Locally

```bash
# 1. Build modular core + precompile WASM reactors
zig build wasm-modular

# 2. Configure upstream Ethereum RPC URL for lazy state injection
cd cloudflare
echo 'UPSTREAM_RPC_URL=https://ethereum-rpc.publicnode.com' > .dev.vars

# 3. Start local Wrangler dev server
wrangler dev
```

The module entry imports the compiled core and precompiles 01, 02, 04 and
100 from `zig-out/bin`. The independent handler in `evm-worker.ts` also
accepts injected modules or a WASM URL for other hosts. Check both bundles
from `cloudflare/` before publishing. Genesis needs no EVM binaries.

```sh
wrangler deploy --dry-run --env ""
wrangler deploy --dry-run --env genesis
```

## Example Request

```bash
curl -sS http://127.0.0.1:8787 \
  -H 'content-type: application/json' \
  -d '{
    "jsonrpc": "2.0",
    "id": 1,
    "method": "eth_call",
    "params": [{"to": "0x0000000000000000000000000000000000000004", "data": "0xdeadbeef"}, "latest"]
  }'
```

The identity precompile should return `result: "0xdeadbeef"`. Check the result even when HTTP status is 200.

## Diagnose requests

Start with `GET /readyz`. A 503 means neither a bound module nor a nonblank
WASM URL is configured. A 200 does not establish that the binary compiles,
precompiles load or the upstream answers. Send the example call above in
staging and inspect its JSON-RPC result before admitting traffic.

The EVM Worker emits one `evm.request` log at response construction. Filter
by `route`, `status` and `outcome`. A JSON-RPC batch can return HTTP 200 and
still contain failed calls. The `batch` flag distinguishes a batch from a
single entry. Sum the six `counts` fields to get the entry count. A request
rejected before JSON-RPC dispatch contributes no entries.

| Count | First check |
| --- | --- |
| `ok` | Compare successful calls with the total number of entries. |
| `invalid` | Check the method, request shape and supported options in a synthetic request. |
| `setup` | Check WASM configuration, binary compatibility and chain settings. |
| `internal` | Check runtime failures and upstream availability. |
| `reverted` | Inspect the caller's transaction result, including access-list replay. |
| `failedTrace` | Inspect the failed execution in the trace returned to the caller. |

For the genesis proxy, filter `genesis.request` by `chain` and `outcome`.
A 502 separates `transport_error` (no upstream response), `upstream_error`
(non-success, see `upstreamStatus`) and `empty_body` (missing response
stream). Check the registry and the affected chain independently.

Plot request rates by outcome and p95 `durationMs` by route. Genesis timing
ends at response construction, before the stream is consumed. Track setup
and internal errors separately from contract reverts. Compare the totals
with platform request counts before treating log-derived rates as complete.
Keep request IDs, method strings, headers, URLs, bytecode, calldata and raw
exceptions out of these application logs. The [Workers Logs configuration](https://developers.cloudflare.com/workers/observability/logs/workers-logs/)
redacts query strings and disables invocation logging. Automatic tracing
is off because upstream URLs can contain credentials.

Run the diagnostics tests without a network or binary from the project root.

```sh
bun test ./ts/worker-observability.test.ts ./ts/genesis-worker.test.ts
```

Build the full binary with `zig build wasm` and run
`bun test ./ts/worker-rpc.test.ts` for the real execution checks.

## Deploy

```bash
cd cloudflare
wrangler secret put UPSTREAM_RPC_URL
wrangler deploy

# Deploy the genesis proxy worker separately:
wrangler deploy --env genesis
```
