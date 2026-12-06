# Guillotine Mini Agent Productivity Evals

Deterministic offline evaluation suite measuring whether AI agents (and our DevX scripts) accurately diagnose cache knees, branch misprediction penalties, static I-cache/spill bloat, procedural stress workloads, and observability hygiene in `guillotine-mini`.

```sh
node evals/validate-suite.mjs
node evals/runner.mjs --self-check
smthrs test //evals:check-suite //evals:self-check
```
