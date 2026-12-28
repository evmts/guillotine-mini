// Workers module syntax loads precompiled modules. Keep the request handler
// importable by SDK consumers and tests that supply their own WASM sources.
import wasm from "../zig-out/bin/guillotine_mini_core.wasm";
import ecrecover from "../zig-out/bin/precompile-01.wasm";
import sha256 from "../zig-out/bin/precompile-02.wasm";
import identity from "../zig-out/bin/precompile-04.wasm";
import p256verify from "../zig-out/bin/precompile-100.wasm";
import { handleEvmWorkerRequest, type EvmWorkerEnv } from "./evm-worker.ts";

const precompiles = [ecrecover, sha256, identity, p256verify];

export default {
  fetch(request: Request, env: EvmWorkerEnv): Promise<Response> {
    return handleEvmWorkerRequest(request, env, { wasm, precompiles });
  },
};
