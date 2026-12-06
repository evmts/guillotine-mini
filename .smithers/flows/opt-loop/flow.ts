import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const baseline = CiJob.make("opt-loop-baseline", {
  steps: [
    {
      name: "doctor-and-lint",
      run: "bash scripts/agent-env.sh --doctor && node scripts/observability-lint.mjs --stats",
    },
    {
      name: "procedural-stress-gen",
      run: "node scripts/bench-gen.mjs --seed 1337 --count 12 --out .bench-results/procedural-workloads.json",
    },
    {
      name: "capture-microarch-and-static-profile",
      run: [
        "bash scripts/agent-env.sh -- zig build bench-microarch-build -Doptimize=ReleaseFast",
        "./zig-out/bin/bench_microarch --iterations=15 --warmup=3 --check-invariants --json .bench-results/opt-loop-microarch.json",
        "node scripts/arch-profile.mjs static --binary ./zig-out/bin/bench_microarch --write-baseline .bench-results/opt-loop-static.json || true",
      ].join("\n"),
    },
  ],
})

const verify = CiJob.make("opt-loop-verify", {
  needs: ["opt-loop-baseline"],
  steps: [
    {
      name: "spec-and-microarch-tests",
      run: "bash scripts/agent-env.sh -- zig build test-microarch && node evals/runner.mjs --self-check",
    },
  ],
})

export default Flow.make("opt-loop", {
  description:
    "Repeatable hypothesis -> microarch/static LLVM-MCA profile -> statistical gate optimization loop for guillotine-mini.",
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
    baseline: CiJob.Result,
    verify: CiJob.Result,
  }),
  body: () =>
    Node.all({
      baseline: baseline.call(),
      verify: verify.call(),
    }),
})
