import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const microarchRun = CiJob.make("microarch-regression-audit", {
  steps: [
    {
      name: "observability-lint",
      run: "node scripts/observability-lint.mjs --stats",
    },
    {
      name: "microarch-unit-and-layout-tests",
      run: "bash scripts/agent-env.sh -- zig build test-microarch",
    },
    {
      name: "microarch-bench-releasefast",
      run: [
        "bash scripts/agent-env.sh -- zig build bench-microarch -Doptimize=ReleaseFast -- --iterations=15 --warmup=3 --check-invariants --json .bench-results/microarch-latest.json",
        "arch=$(uname -m); os=$(uname -s | tr '[:upper:]' '[:lower:]')",
        "base=\"reports/microarch-baselines/${arch}-${os}.json\"",
        "if [ -f \"$base\" ]; then node scripts/arch-profile.mjs compare \"$base\" .bench-results/microarch-latest.json --max-regression-pct 10; fi",
      ].join("\n"),
    },
    {
      name: "agent-evals-self-check",
      run: "node evals/validate-suite.mjs && node evals/runner.mjs --self-check",
    },
  ],
})

export default Flow.make("microarch-audit", {
  description:
    "Run CPU cache-pressure ladders, branch-prediction pairs, hot-struct layout gates, observability lint, and agent evals.",
  capabilities: ["sandbox:job"],
  modelInvocable: true,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String,
  },
  success: Schema.Struct({
    audit: CiJob.Result,
  }),
  body: () =>
    Node.all({
      audit: microarchRun.call(),
    }),
})
