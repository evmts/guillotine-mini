---
title: Guillotine Mini Wiki Overview
tags: [overview, evm, zig, smithers, tevm]
---

# Guillotine Mini Wiki

Welcome to the engineering knowledge base for **`evmts/guillotine-mini`**, a minimal, formally verified, specification-first Ethereum Virtual Machine (EVM) in Zig supporting Frontier through Osaka (**66,652 / 66,652 official EEST tests passing**) plus Glamsterdam (Amsterdam) and Bogotá EIP-8141 / post-quantum extensions, a **51-symbol C & WASM ABI**, an **EVMC ABI 12 shared library**, a zero-dependency **`@tevm/guillotine-mini`** universal TypeScript/WASM SDK, a live browser WASM debugger (`https://mini.tevm.sh/play`), and an executable Lean 4 differential oracle with **243 machine-checked theorems (0 `sorry`)**.

This wiki is Obsidian-compatible: every `[[wikilink]]` resolves cleanly inside Smithers Cloud's Wiki plugin (`https://smithers.sh/evmts/guillotine-mini`), local Obsidian vaults, and automated CI link checks (`bun .smithers/scripts/sync-wiki-feed.ts --check`).

## Knowledge Map

```mermaid
flowchart LR
  O["[[Overview]]"] --> A["[[Architecture]]"]
  O --> M["[[Mythical-History]]"]
  O --> H["[[Hardforks-and-Specs]]"]
  O --> D["[[Decisions]]"]
  O --> T["[[Trust-and-Security]]"]
  O --> F["[[Factory-and-Operations]]"]
  O --> B["[[Backpressure-and-Quality]]"]
  F --> T
  F --> B
  A --> H
  A --> D
```

## Core Pages

- **[[Architecture]]** — Subsystem boundaries across `Evm`, `Frame`, `CompiledCode`, `HostInterface`, `Storage`, `Inspector`, `Simulation`, `Debugger`, `Flamegraph`, `EVMC` (`evmc_exports.zig`), `root_c.zig` (51 exports), `ts/` SDK, and URL-pinned Voltaire crypto linkage.
- **[[Mythical-History]]** — The commit-by-commit chronicle of `guillotine-mini` from `zig init` (`4e5d05e3`) through `v0.1.0`, `v0.2.0`, and Bogotá EIP-8141 (66,652/66,652 EEST, 243 Lean 4 proofs, Glamsterdam, universal TS/WASM SDK, EVMC 12, and browser playground).
- **[[Hardforks-and-Specs]]** — Frontier through Osaka 100% EEST parity, Glamsterdam (Amsterdam) EIPs, Python `execution-specs` authority, 7-checkpoint spec-fix debugging, and Lean 4 formal verification.
- **[[Decisions]]** — Durable Architectural Decision Records (ADRs) explaining why the engine, ABI, client carve-out, URL-pinned Voltaire, build graph, and factory are built the way they are.
- **[[Trust-and-Security]]** — Security-by-construction trust boundaries separating Maintainer and Smithers-controlled sandboxes from encouraged untrusted contributor runs, preventing cache poisoning and gate bypass.
- **[[Factory-and-Operations]]** — How `smithers.sh/evmts/guillotine-mini` runs publicly: personalized Maintainer/Contributor/Viewer UI, shared object store (`build.smithers.sh`), authenticated Cloud MCP server, one-time sandbox auth, and automated releases and docs publishing.
- **[[Backpressure-and-Quality]]** — The Lighthouse-style Backpressure Audit Report, Uphill 6-category continuous metrics, TigerStyle bounds, and WASM byte budgets.

## Where Guillotine Mini Sits in the Tevm Stack

| Layer | Project | Role |
| --- | --- | --- |
| Primitives & Crypto | [Voltaire](https://voltaire.tevm.sh) (`evmts/voltaire`) | Ethereum primitives (`Address`, `Hash`, `U256`, RLP, ABI, SSZ) and native cryptography in Zig, TypeScript, and C ABI |
| EVM Engines | [Guillotine](https://guillotine.tevm.sh) (`evmts/guillotine`) | High-performance Zig `0.17.1` EVM (3-tier adaptive execution, native JIT, Block-STM, L2/multi-chain, C/EVMC/Node-API/Bun) |
| | **Guillotine Mini** ([mini.tevm.sh](https://mini.tevm.sh), `evmts/guillotine-mini`) | Minimal spec-first Zig reference EVM, 51-symbol C/WASM ABI, EVMC 12 lib, `@tevm/guillotine-mini` SDK, 243-theorem Lean 4 oracle |
| Nodes & Plugins | [ZEVM](https://zevm.sh) (`evmts/zevm`) | Embeddable Zig Ethereum execution and light-client node (`Voltaire` + `Guillotine`, `flat_lsm`, JSON-RPC, Engine API, shadow-diff, MCP) |
| | [`ape-zevm`](https://github.com/evmts/ape-zevm) (`evmts/ape-zevm`) | ApeWorX Python plugin for ZEVM |
| | [Tevm](https://tevm.sh) (`evmts/tevm`) | TypeScript Ethereum node and developer toolkit for Browser, Bun, Deno, and Node.js |
| | [`tevm-effect`](https://github.com/evmts/tevm-effect) (`evmts/tevm-effect`) | Effect-native Tevm interface over ZEVM and Voltaire |
| Apps & Frameworks | [Stax](https://stack.tevm.sh) (`evmts/stax`) | Local-first, agentic full-stack Ethereum framework, Simulator Studio, and trustless wallet browser |
| | [Tevm Games](https://games.tevm.sh) (`evmts/tevm-games`) | Local-first browser arcade with Zig/WASM games and verifiable state channels on Base |
| Benchmarks | [`benchmark-methodology`](https://github.com/evmts/benchmark-methodology) · [`evm-client-benchmarks`](https://github.com/evmts/evm-client-benchmarks) | Cross-client Ethereum execution benchmarks ([benchmarks.tevm.sh](https://benchmarks.tevm.sh)) |

Repository CI, caching, audits, and agent workflows run on [Smithers](https://smithers.sh) (`[[Factory-and-Operations]]`), which is maintainer engineering tooling and never a runtime dependency for Tevm users.
