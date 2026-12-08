# Native Zig & ZEVM integration

This release supplies bounded pre-op opcode traces, preserves execution error
names, and verifies native unit fixtures for registered parent frames and
Ethereum truncated-PUSH zero padding on Zig `0.17.1`.

`build.zig.zon` pins `evmts/voltaire` by immutable GitHub archive URL and Zig
content hash (matching the revision recorded in `native-dependencies.json`), so
standalone `zig fetch --save` builds work with zero sibling checkouts. Native
Zig consumers (such as `evmts/zevm` differential tests or standalone C/EVMC
hosts) import the `guillotine_mini` Zig module or link `libguillotine_mini.a` /
`libguillotine_mini_evmc.{so,dylib}` directly.
