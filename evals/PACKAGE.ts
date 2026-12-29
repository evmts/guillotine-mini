import { Smithers as S } from "@smthrs/targets"

const evalSources = S.Filegroup({
  srcs: [S.glob("**")],
})

const checkSuite = S.Shell.Test({
  bin: S.Host.bin("node"),
  args: ["evals/validate-suite.mjs"],
  data: [evalSources],
  sandbox: "none",
})

const selfCheck = S.Shell.Test({
  bin: S.Host.bin("node"),
  args: ["evals/runner.mjs", "--self-check"],
  data: [
    evalSources,
    S.file("//scripts/arch-profile.mjs"),
    S.file("//scripts/bench-gen.mjs"),
    S.file("//scripts/observability-lint.mjs"),
    S.file("//scripts/agent-env.sh"),
    S.file("//AGENTS.md"),
    S.file("//PACKAGE.ts"),
    S.file("//build.zig"),
    S.file("//build.zig.zon"),
    S.file("//src/bench_microarch.zig"),
    S.file("//src/pmu.zig"),
  ],
  sandbox: "none",
})

export const Package = S.Package({
  targets: {
    "eval-sources": evalSources,
    "check-suite": checkSuite,
    "self-check": selfCheck,
  },
})
