# Guillotine Mini Agent Productivity Evals

Deterministic offline evaluation suite measuring whether AI agents (and our DevX scripts) accurately diagnose cache knees, branch misprediction penalties, static I-cache/spill bloat, procedural stress workloads, and observability hygiene in `guillotine-mini`.

```sh
node --test evals/suite.test.mjs
node evals/validate-suite.mjs
node evals/runner.mjs --self-check
smthrs test //evals:check-suite //evals:self-check
```

The observability check compares the version in `build.zig.zon` with both
`pinned_zig` and `zig_version` from `bash scripts/agent-env.sh --doctor`.
It also requires `zig_match` to be true. If the declared version differs,
synchronize the doctor with the build manifest. If only the executable
differs, inspect `zig_path` and select the required Zig before retrying.
