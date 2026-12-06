/**
 * The personalized Smithers Cloud homepage for evmts/guillotine-mini
 * (https://smithers.sh/evmts/guillotine-mini).
 *
 * Projected into .smithers/home.json by `.smithers/scripts/project-home.ts --write`
 * and verified by `//.smithers:home-check` against the @smthrs/views Home schema.
 *
 * Audience model (contributors: "role"):
 * - Maintainers (roninjin10, fucory): Today control plane + Contribute + Public Showcase (+ View-as switcher)
 * - Contributors (signed-in contributors with a role): Contribute + Public Showcase (+ View-as switcher)
 * - Viewers (everyone, including signed-out visitors): Public Showcase + Docs tab + Live Audit + Wiki links
 */

export const homeDocument = {
  docs: "https://mini.tevm.sh/llms.txt",
  contributors: "role",
  sections: [
    {
      title: "Today",
      audience: "maintainer",
      blocks: [
        {
          type: "action",
          flow: "branch.new",
          title: "New branch",
          key: "b",
        },
        {
          type: "issues",
          title: "Issues and pull requests",
        },
        {
          type: "stack",
          title: "TODO stack",
        },
        {
          type: "runs",
          title: "Recent runs",
        },
        {
          type: "app",
          flow: "issue.implement",
          title: "Implement an issue",
          picture: "issue",
        },
        {
          type: "app",
          flow: "prs.triage",
          title: "Triage a PR",
          picture: "review",
        },
        {
          type: "links",
          title: "Maintainer operations",
          links: [
            { label: "Live WASM Playground", url: "https://mini.tevm.sh/play" },
            { label: "Lighthouse Audit Report", url: "https://mini.tevm.sh/audit/" },
            { label: "Project Wiki", url: "https://smithers.sh/evmts/guillotine-mini/blob/main/.smithers/wiki/Overview.md" },
            { label: "Mythical History", url: "https://smithers.sh/evmts/guillotine-mini/blob/main/.smithers/wiki/Mythical-History.md" },
            { label: "GitHub Actions", url: "https://github.com/evmts/guillotine-mini/actions" },
            { label: "Release Pipeline", url: "https://github.com/evmts/guillotine-mini/actions/workflows/release.yml" },
            { label: "Smithers Cloud MCP", url: "https://smithers.sh/evmts/guillotine-mini/mcp" },
          ],
        },
      ],
    },
    {
      title: "Contribute",
      audience: "contributor",
      blocks: [
        {
          type: "code",
          title: "Set up and run untrusted checks locally",
          language: "sh",
          code: [
            "zig build unit && zig build test-trace && zig build test-evmc",
            "bun test ./ts/",
            "bun .smithers/scripts/run-trusted-ci.ts --untrusted ci '//...'",
            "uphill --compact",
          ].join("\n"),
        },
        {
          type: "code",
          title: "Connect your agent via Smithers Cloud MCP",
          language: "sh",
          code: [
            "claude mcp add guillotine-mini --transport http https://smithers.sh/evmts/guillotine-mini/mcp",
            "codex mcp add guillotine-mini --url https://smithers.sh/evmts/guillotine-mini/mcp",
            "agy mcp add guillotine-mini --transport http https://smithers.sh/evmts/guillotine-mini/mcp",
          ].join("\n"),
        },
        {
          type: "cards",
          title: "How a change lands",
          cards: [
            {
              title: "Run untrusted locally",
              text: "Contributors are encouraged to run tests, EEST conformance, flows, and Lighthouse audits locally with read-only cache access.",
            },
            {
              title: "Trusted merge gates",
              text: "Only Smithers-controlled sandboxes and maintainers write the shared cache or satisfy merge gates.",
            },
            {
              title: "Spec-first evidence",
              text: "Cite the Python execution-specs line and include a minimal failing regression before writing a fix.",
            },
            {
              title: "Person-only merge",
              text: "Agents reproduce, review, and report backpressure. Only a human maintainer approves and lands to main.",
            },
          ],
        },
        {
          type: "flows",
          title: "Factory flows",
        },
        {
          type: "links",
          title: "Contributor links",
          links: [
            { label: "Issues", url: "https://smithers.sh/evmts/guillotine-mini/issues" },
            { label: "Pull requests", url: "https://smithers.sh/evmts/guillotine-mini/pulls" },
            { label: "Backpressure Audit", url: "https://mini.tevm.sh/audit/" },
            { label: "Project Wiki", url: "https://smithers.sh/evmts/guillotine-mini/blob/main/.smithers/wiki/Overview.md" },
            { label: "Mythical History", url: "https://smithers.sh/evmts/guillotine-mini/blob/main/.smithers/wiki/Mythical-History.md" },
            { label: "Contributing Guide", url: "https://smithers.sh/evmts/guillotine-mini/blob/main/CONTRIBUTING.md" },
          ],
        },
        {
          type: "prompt",
          title: "Work on Guillotine Mini",
          placeholder: "Describe a failing spec test, opcode, gas, Glamsterdam, or ABI change...",
        },
      ],
    },
    {
      audience: "everyone",
      blocks: [
        {
          type: "hero",
          title: "Guillotine Mini",
          tagline: "Minimal, formally verified, universal EVM in Zig, C, EVMC, and WebAssembly.",
          text: "100% Frontier through Osaka EEST conformance (66,652 tests), Glamsterdam + Bogotá EIP-8141 EIPs, 243 Lean 4 theorems with zero sorrys, 51 C and WASM exports, EVMC ABI 12 shared library, and a 92.8 KiB gzipped modular WASM core.",
          install: "npm install @tevm/guillotine-mini",
          announcement: {
            label: "66,652/66,652 EEST pass, 243 Lean 4 proofs, Glamsterdam + Bogotá EIP-8141, and browser debugger",
            url: "https://mini.tevm.sh/play",
          },
          actions: [
            { label: "Live WASM Playground", url: "https://mini.tevm.sh/play" },
            { label: "Read the docs", url: "https://mini.tevm.sh" },
            { label: "Lighthouse Audit", url: "https://mini.tevm.sh/audit/" },
          ],
        },
        {
          type: "code",
          file: "execute.ts",
          language: "ts",
          code: [
            'import { createEvm } from "@tevm/guillotine-mini"',
            "",
            "using evm = await createEvm({",
            '  wasm: await fetch("/wasm/guillotine_mini.wasm"),',
            '  hardfork: "osaka",',
            "})",
            "",
            "const result = evm.execute({",
            '  bytecode: "0x602a5f5260205ff3",',
            "  gas: 100_000n,",
            "})",
            "console.log(result.outputHex, result.gasUsed)",
          ].join("\n"),
        },
        {
          type: "stats",
          stats: [
            { value: "66,652 / 66,652", label: "Official Frontier to Osaka EEST pass" },
            { value: "243 theorems", label: "Lean 4 formal proofs with zero sorrys" },
            { value: "92.8 KiB gzip", label: "Modular WASM core with 51 C exports" },
            { value: "8 Glamsterdam EIPs", label: "EIP-7708, 7843, 7928, 7954, 8024, 8037, 8038, 8246" },
          ],
        },
        {
          type: "cards",
          title: "Why Guillotine Mini",
          cards: [
            {
              title: "100% EEST conformance",
              text: "Every single Frontier through Osaka state test in official execution-spec-tests v21.0.3 passes in 18.5 seconds in CI.",
            },
            {
              title: "243 Lean 4 theorems",
              text: "Executable Lean 4 EVM specification with multi-frame rollback, Glamsterdam EIP-8037, and Bogotá EIP-8141 proofs, zero sorrys, and 14,784 diff vectors.",
            },
            {
              title: "Run anywhere in 92.8 KiB",
              text: "Zero-dependency TypeScript SDK with a 1 KB WASI shim runs identically in browsers, Cloudflare Workers, Deno, Bun, and Node.",
            },
            {
              title: "51 C ABI and EVMC 12 exports",
              text: "Single-header C99 API, EVMC ABI 12 shared library, async state injection, SVG gas flamegraphs, and ABI revert decoding.",
            },
            {
              title: "Glamsterdam ready",
              text: "Implements SLOTNUM, DUPN/SWAPN/EXCHANGE, 64 KiB code limits, 2D state gas reservoirs, ETH transfer logs, and BAL recording.",
            },
            {
              title: "Public coding factory",
              text: "Incremental Smithers CI over a shared object store, public MCP server, live browser playground, and Lighthouse audit reports.",
            },
          ],
        },
        {
          type: "markdown",
          title: "Live Backpressure Audit",
          path: ".smithers/audit/latest.md",
        },
        {
          type: "cards",
          title: "Knowledge Base and Tevm Stack",
          cards: [
            {
              label: "Playground",
              title: "Live Browser WASM Debugger",
              text: "Execute real bytecode in WebAssembly with EIP-3155 time-travel scrubbing, SVG gas flamegraphs, and RPC tx replay.",
              url: "https://mini.tevm.sh/play",
            },
            {
              label: "Wiki",
              title: "Architecture and Decisions",
              text: "Obsidian-compatible engineering wiki covering Evm, Frame, Glamsterdam, and security boundaries.",
              url: "https://smithers.sh/evmts/guillotine-mini/blob/main/.smithers/wiki/Overview.md",
            },
            {
              label: "Saga",
              title: "Mythical History",
              text: "The commit-by-commit chronicle from zig init to 66,652 EEST pass, 243 Lean 4 proofs, and Bogotá EIP-8141.",
              url: "https://smithers.sh/evmts/guillotine-mini/blob/main/.smithers/wiki/Mythical-History.md",
            },
            {
              label: "Primitives",
              title: "Voltaire",
              text: "Ethereum primitives and native cryptography in Zig, TypeScript, and C ABI. Foundation of the Tevm stack.",
              url: "https://voltaire.tevm.sh",
            },
            {
              label: "High-speed EVM",
              title: "Guillotine",
              text: "High-performance Zig EVM with 3-tier adaptive execution, native JIT, Block-STM, L2, and multi-chain support.",
              url: "https://guillotine.tevm.sh",
            },
            {
              label: "Zig Node",
              title: "ZEVM",
              text: "Embeddable Zig Ethereum execution and light-client node built on Voltaire and Guillotine.",
              url: "https://zevm.sh",
            },
            {
              label: "TS Toolkit",
              title: "Tevm",
              text: "TypeScript Ethereum node and developer toolkit for Browser, Bun, Deno, and Node.js.",
              url: "https://tevm.sh",
            },
            {
              label: "Full-Stack",
              title: "Stax",
              text: "Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser.",
              url: "https://stack.tevm.sh",
            },
            {
              label: "Arcade",
              title: "Tevm Games",
              text: "Local-first browser arcade with Zig/WASM games and verifiable state channels on Base.",
              url: "https://games.tevm.sh",
            },
          ],
        },
        {
          type: "releases",
          title: "Releases",
          releases: [
            {
              name: "v0.2.0",
              url: "https://github.com/evmts/guillotine-mini/releases/tag/v0.2.0",
              date: "2026-11-27",
              summary: "Standalone zig fetch, 66,652/66,652 EEST pass, 210 Lean 4 theorems, universal TS/WASM SDK, EVMC 12 lib, 8 Glamsterdam EIPs, and live WASM debugger.",
            },
            {
              name: "v0.1.0",
              url: "https://github.com/evmts/guillotine-mini/releases/tag/v0.1.0",
              date: "2026-11-25",
              summary: "First tagged release with Frontier through Osaka support, WASI WASM reactor, C FFI, and Lean 4 oracle.",
            },
          ],
          more: {
            label: "All releases",
            url: "https://github.com/evmts/guillotine-mini/releases",
          },
        },
        {
          type: "links",
          title: "Public MCP and Resources",
          links: [
            { label: "Live WASM Playground", url: "https://mini.tevm.sh/play" },
            { label: "Docs (mini.tevm.sh)", url: "https://mini.tevm.sh" },
            { label: "Public MCP Endpoint", url: "https://smithers.sh/evmts/guillotine-mini/mcp" },
            { label: "GitHub Mirror", url: "https://github.com/evmts/guillotine-mini" },
            { label: "execution-specs", url: "https://github.com/ethereum/execution-specs" },
          ],
        },
        {
          type: "prompt",
          title: "Questions about Guillotine Mini?",
          placeholder: "Ask about opcodes, hardforks, Glamsterdam, gas rules, WASM, or the factory...",
        },
      ],
    },
  ],
} as const
