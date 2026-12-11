/**
 * The coding factory for evmts/guillotine-mini (https://smithers.sh/evmts/guillotine-mini):
 * featured flows, Dispatcher rules, GitHub switchover policy, saved issue views,
 * workflow transitions, and lane machine requirements.
 *
 * Projected into .smithers/factory.json by //.smithers:factory-write and verified
 * by //.smithers:factory-check. The personalized Maintainer / Contributor / Viewer
 * homepage lives in .smithers/HOME.ts and projects to .smithers/home.json via
 * //.smithers:home-check.
 */
import { Smithers as S } from "@smthrs/targets"

// Pure data Trigger.Binding helpers matching @smthrs/triggers Trigger.Binding
// schema verbatim without requiring root node_modules in a Zig repository.
const bind = (
  flow: string,
  on:
    | { readonly _tag: "Push"; readonly branches?: ReadonlyArray<string>; readonly tags?: ReadonlyArray<string> }
    | { readonly _tag: "PullRequest"; readonly branches?: ReadonlyArray<string>; readonly actions?: ReadonlyArray<string> }
    | { readonly _tag: "Manual" }
    | {
        readonly _tag: "Cron"
        readonly cron: string
        readonly timezone?: string
        readonly overlap?: "skip" | "buffer-one" | "supersede"
        readonly catchUp?: "none" | "one" | "all"
      },
  title: string
) => ({ _tag: "TriggerBinding" as const, flow, on, title })

export const review = S.Flow({
  flow: "checks/review",
  featured: true,
  summary: "Review gas order, hardfork gating, state rollback, Zig memory safety, and C/WASM ABI changes.",
})

export const specFix = S.Flow({
  flow: "spec-fix",
  featured: true,
  summary: "Fix one failing ethereum/tests or execution-spec-tests case against the Python reference.",
})

export const issueRepro = S.Flow({
  flow: "issue/repro",
  featured: true,
  summary: "Reproduce an EVM defect with a minimal trace divergence before planning a fix.",
})

export const issuePoc = S.Flow({
  flow: "issue/poc",
  featured: true,
  summary: "Implement a bounded fix with a failing regression first, spec evidence, and memory-safety checks.",
})

export const prTriage = S.Flow({
  flow: "pr-triage",
  featured: true,
  summary: "Assess PR readiness from its diff and supplied CI evidence without approving or merging.",
})

export const ciFlow = S.Flow({
  flow: "ci",
  featured: true,
  summary: "Run Smithers Cloud CI gates: trust tests, wiki integrity, TypeScript SDK suites, and Lighthouse audit.",
})

export const uphillFlow = S.Flow({
  flow: "uphill",
  featured: true,
  summary: "Score TigerStyle safety, footprint, Lean 4 proofs, and docs with Uphill and Lighthouse backpressure.",
})

export const auditReportFlow = S.Flow({
  flow: "audit-report",
  featured: true,
  summary: "Generate the Lighthouse-style Backpressure Audit Report with execution trust provenance.",
})

export const wikiRefreshFlow = S.Flow({
  flow: "wiki-refresh",
  featured: false,
  summary: "Validate Obsidian wikilinks, refresh Mythical History, and emit the Smithers Cloud wiki feed.",
})

export const docsPublishFlow = S.Flow({
  flow: "docs-publish",
  featured: false,
  summary: "Rebuild the mini.tevm.sh Vocs site with fresh llms.txt and embedded Lighthouse audit report.",
})

export const releaseFlow = S.Flow({
  flow: "release",
  featured: false,
  summary: "Verify release readiness, checksums, and reproducible native and WASM artifacts before publishing.",
})

export const gardeningFlow = S.Flow({
  flow: "gardening",
  featured: false,
  summary: "Daily repository gardening across companion docs, wiki/home parity, Lean 0-sorry, TS SDK, and Uphill checks.",
})

export const depsRebuildFlow = S.Flow({
  flow: "deps-rebuild",
  featured: true,
  summary: "Daily upstream voltaire pin drift check, WASM size budget (<= 240,000 B), Lean 0-sorry, and *.zig.md companion doc parity.",
})

export const microarchAuditFlow = S.Flow({
  flow: "microarch-audit",
  featured: true,
  summary: "CPU cache-pressure ladders (L1/L2/L3), branch-prediction sensitivity pairs, hot-struct layout gates, observability lint, and agent evals.",
})

export const optLoopFlow = S.Flow({
  flow: "opt-loop",
  featured: true,
  summary: "Repeatable hypothesis -> microarch/LLVM-MCA profile -> statistical Mann-Whitney U gate optimization loop.",
})

export const factory = S.Factory({
  summary: "Spec-first Zig EVM with C/WASM ABI, Lean 4 oracle, shared Smithers Cloud cache, and Lighthouse backpressure.",
  flows: [
    review,
    specFix,
    issueRepro,
    issuePoc,
    prTriage,
    ciFlow,
    uphillFlow,
    auditReportFlow,
    wikiRefreshFlow,
    docsPublishFlow,
    releaseFlow,
    gardeningFlow,
    depsRebuildFlow,
    microarchAuditFlow,
    optLoopFlow,
  ],
  on: {
    "issue.labeled:todo": {
      flow: "issue/poc",
      description: "Build a failing regression and bounded PoC for every maintainer-accepted TODO",
    },
    "change.opened": {
      flow: "checks/review",
      description: "Review every Change for execution-specs parity, gas, memory safety, and ABI stability",
    },
    "change.updated": {
      flow: "checks/review",
      description: "Re-review every updated Change",
    },
    "change.landed": {
      flow: ["wiki-refresh", "audit-report", "docs-publish"],
      description: "Refresh the wiki, Mythical History, Lighthouse audit report, and docs after landing",
    },
  },
  triggers: {
    "manual-uphill": bind("uphill", { _tag: "Manual" }, "Run Uphill audit"),
    "ci-main": bind("ci", { _tag: "Push", branches: ["main"] }, "Guillotine Mini CI on main"),
    "ci-pr": bind("ci", { _tag: "PullRequest" }, "Guillotine Mini CI on pull request"),
    "uphill-main": bind("uphill", { _tag: "Push", branches: ["main"] }, "Lighthouse backpressure audit on main"),
    "uphill-pr": bind("uphill", { _tag: "PullRequest" }, "Lighthouse backpressure audit on pull request"),
    "wiki-main": bind("wiki-refresh", { _tag: "Push", branches: ["main"] }, "Verify Obsidian wiki and Mythical History"),
    "docs-main": bind("docs-publish", { _tag: "Push", branches: ["main"] }, "Rebuild mini.tevm.sh docs and llms.txt"),
    "release-tag": bind("release", { _tag: "Push", tags: ["v*"] }, "Verify release artifacts and checksums"),
    "nightly-audit": bind(
      "audit-report",
      { _tag: "Cron", cron: "0 3 * * *", timezone: "UTC", overlap: "skip" },
      "Nightly Lighthouse backpressure audit on main"
    ),
    "gardening-daily": bind(
      "gardening",
      { _tag: "Cron", cron: "20 6 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" },
      "Daily repository gardening"
    ),
    "gardening-manual": bind("gardening", { _tag: "Manual" }, "Run Daily repository gardening"),
    "deps-rebuild-daily": bind(
      "deps-rebuild",
      { _tag: "Cron", cron: "30 4 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" },
      "Daily voltaire pin, WASM budget, and Lean check"
    ),
    "deps-rebuild-manual": bind(
      "deps-rebuild",
      { _tag: "Manual" },
      "Run Daily voltaire pin, WASM budget, and Lean check"
    ),
    "microarch-audit-daily": bind(
      "microarch-audit",
      { _tag: "Cron", cron: "15 5 * * *", timezone: "America/Los_Angeles", overlap: "skip", catchUp: "none" },
      "Daily microarchitecture cache/branch regression audit"
    ),
    "microarch-audit-manual": bind(
      "microarch-audit",
      { _tag: "Manual" },
      "Run microarchitecture cache/branch regression audit"
    ),
    "opt-loop-manual": bind(
      "opt-loop",
      { _tag: "Manual" },
      "Run guided microarch/LLVM-MCA optimization loop"
    ),
  },
  github: S.Github.Policy({
    mirror: "push",
    issues: "two-way",
    changes: "land",
    maintainers: ["roninjin10", "fucory"],
    dailyTokens: 1_000_000_000,
    protectedPaths: [
      "src/evm.zig",
      "src/frame.zig",
      "src/instructions",
      "src/precompiles",
      "src/root_c.zig",
      "build.zig",
      "build.zig.zon",
      "native-dependencies.json",
      ".smithers",
      ".github",
      ".agents/uphill",
      "PACKAGE.ts",
      "AGENTS.md",
      "CLAUDE.md",
    ],
  }),
  policy: {
    lifecycle: { docs: "evergreen", tests: "evergreen" },
    // Smithers Cloud MCP permission scopes. The release PR workflow in AGENTS.md uses GitHub.
    approvals: { approve: "person", merge: "person" },
  },
  machine: {
    vcpus: 4,
    memoryMiB: 8192,
    tools: ["zig", "bun", "node", "cargo", "rustc", "jj", "uphill"],
  },
  issueViews: [
    { id: "needs-triage", title: "Needs triage", state: "open", labels: ["proposed"] },
    { id: "todos", title: "Accepted TODOs", state: "open", labels: ["todo"] },
    { id: "spec-bugs", title: "Spec parity bugs", state: "open", labels: ["spec-bug"] },
    { id: "wasm-abi", title: "WASM and C ABI", state: "open", labels: ["wasm"] },
    { id: "lean-formal", title: "Lean 4 oracle", state: "open", labels: ["formal-verification"] },
    { id: "good-first", title: "Good first issues", state: "open", labels: ["good-first-issue"] },
  ],
  issueTransitions: [
    { id: "accept", title: "Accept issue", from: "proposed", to: "accepted", actor: "person" },
    { id: "queue-todo", title: "Queue on TODO stack", from: "accepted", to: "todo", actor: "person" },
    { id: "needs-repro", title: "Request minimal repro", to: "needs-repro", actor: "anyone" },
    { id: "mark-verified", title: "Mark spec verified", to: "verified", actor: "person" },
  ],
})
