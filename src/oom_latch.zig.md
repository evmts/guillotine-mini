# src/oom_latch.zig

`OomLatch` wraps the allocator passed to `Evm.init` and records when that allocator refuses an allocation.

## Why it exists

Nested `CALL` and `CREATE` map many internal errors to a failed child frame. That is the correct EVM outcome for errors such as an invalid opcode. It is the wrong outcome for a host out-of-memory condition: the parent frame continues, and the transaction can succeed with a result that differs from the result on a host with more memory.

`src/havoc_fuzz_test.zig` found this with a `CREATE` whose child frame hit a failed allocation. The transaction reported success with 430 gas left instead of 27,942.

## Contract

- `Evm.init` stores the latch inside the `Evm` value and builds `allocator`, `arena` and `tx_arena` on top of it. The `Evm` value must not move after `init`.
- `executeTransaction` clears `tripped` at the start of each transaction.
- Every commit point checks `tripped` first. When it is set, the transaction rolls back to its root checkpoint and reports `OutOfMemory`.
- A refused `resize` or `remap` does not set the latch, because the caller then falls back to `alloc`.

## Evidence

- Inline test: forwarding, latching and reset.
- `src/havoc_fuzz_test.zig`: generated programs run once per allocation index in two modes: that allocation and every later one refused, and only that allocation refused. A run with an induced failure must fail.
