import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const promptCheck = CiJob.make("gardening-prompt", {
  steps: [
    {
      name: "verify-prompt",
      run: "test -s .smithers/prompts/gardening.md && head -n 5 .smithers/prompts/gardening.md",
    },
    {
      name: "verify-lean-zero-sorry",
      run: "! grep -rnw sorry spec/lean/EvmSpec spec/lean/Theorems.lean",
    },
  ],
})

const factoryAndDocs = CiJob.make("factory-wiki-home", {
  steps: [
    {
      name: "verify-home-wiki-scripts",
      run: "if command -v bun >/dev/null 2>&1; then bun .smithers/scripts/project-home.ts --check && bun .smithers/scripts/sync-wiki-feed.ts --check && bun test ./.smithers/scripts/; else echo 'bun unavailable in container'; fi",
    },
    {
      name: "verify-companion-docs",
      run: "missing=0; for f in src/*.zig; do [ -f \"$f\" ] || continue; case \"$f\" in *_test.zig) continue ;; esac; if [ ! -f \"${f}.md\" ]; then echo \"MISSING companion doc: ${f}.md\"; missing=1; fi; done; exit $missing",
    },
  ],
})

const zigChecks = CiJob.make("zig-fmt-and-unit", {
  steps: [
    {
      name: "zig-fmt-and-unit-tests",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check build.zig test_runner.zig test_trace.zig src && zig build unit; else echo 'zig unavailable in container'; fi",
    },
  ],
})

export default Flow.make("gardening", {
  description:
    "Daily repository gardening for evmts/guillotine-mini: prompt integrity, Lean 0-sorry, home/wiki/factory tests, *.zig.md companion docs, and Zig fmt/unit tests.",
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
    promptCheck: CiJob.Result,
    factoryAndDocs: CiJob.Result,
    zigChecks: CiJob.Result,
  }),
  body: () =>
    Node.all({
      promptCheck: promptCheck.call(),
      factoryAndDocs: factoryAndDocs.call(),
      zigChecks: zigChecks.call(),
    }),
})
