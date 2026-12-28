type Route = "preflight" | "health" | "ready" | "rpc" | "unsupported";
export type RpcOutcome = "ok" | "invalid" | "setup" | "internal" | "reverted" | "failedTrace";

/** Fixed-size per HTTP request, even for a batch. Never retain inputs, results or exceptions. */
export class EvmDiagnostics {
  private readonly started = Date.now();
  route: Route = "unsupported";
  batch = false;
  readonly counts: Record<RpcOutcome, number> = {
    ok: 0, invalid: 0, setup: 0, internal: 0, reverted: 0, failedTrace: 0,
  };

  private outcome(status: number) {
    if (status === 503 && this.route === "ready") return "not_ready";
    if (status >= 500) return "internal";
    if (status >= 400) return "client_error";
    const { invalid, setup, internal, reverted, failedTrace } = this.counts;
    return invalid + setup + internal + reverted + failedTrace > 0 ? "rpc_error" : "ok";
  }

  emit(status: number): void {
    try {
      console.log({
        event: "evm.request",
        route: this.route,
        status,
        durationMs: Math.max(0, Date.now() - this.started),
        outcome: this.outcome(status),
        batch: this.batch,
        counts: this.counts,
      });
    } catch {
      // A failed diagnostic sink must preserve both responses and original exceptions.
    }
  }
}
