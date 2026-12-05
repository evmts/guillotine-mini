# `src/frame_tx_state.zig` — Bogotá EIP-8141 Frame Transaction State

## Overview

`src/frame_tx_state.zig` defines the transaction-scoped state machine for Ethereum's **Bogotá / Hegotá EIP-8141 Type `0x06` Frame Transactions** (plus EIP-8250 2D keyed nonces and EIP-8288 post-quantum proof aggregation claims). It mirrors full Guillotine's `src/frame/frame_tx_state.zig` 1:1 so differential testing and the browser WASM playground observe identical semantics.

## Public API

- **Constants**:
  - `MAX_FRAMES = 64`
  - `MAX_VERIFY_GAS = 5_000_000`
  - `ENTRY_POINT_ADDRESS = 0x0000...00aa`
  - `EIP8250_NONCE_MANAGER = 0x0000...8250`
- **Types**:
  - `FrameMode` (`default = 0`, `verify = 1`, `sender = 2`)
  - `ApproveScope` (`execution = 0`, `payment = 1`, `both = 2`)
  - `TxFrame` (`mode`, `target`, `gas_limit`, `data`)
  - `Eip8288Claim` (`scheme`, `data_hash`, `vk_hash`)
  - `FrameTxState` — attached to `Evm.frame_tx` during frame execution and cleared on every `Evm.initTransactionState`.
- **Methods**:
  - `currentFrame()` — returns `frames[current_frame_index]` or `null` when out of bounds.
  - `keyedNonce()` — packs `(nonce_key << 64) | nonce_seq` (EIP-8250).
  - `applyApprove(scope_u8, executing_address, call_depth)` — enforces EIP-8141 `APPROVE` (`0xAA`) authority and one-way monotonic latching.
  - `readTxParam(param_id)` / `readTxParamSize(param_id)` — backs `TXPARAMLOAD` (`0xB0`), `TXPARAMSIZE` (`0xB1`), and `TXPARAMCOPY` (`0xB2`) for scalar IDs `0x00..0x0a`.
  - `readFrameData(frame_idx)` — backs `FRAMEDATALOAD` (`0xB3`) and `FRAMEDATACOPY` (`0xB4`) with `VERIFY` calldata privacy masking.
  - `readFrameParam(frame_idx, field_id)` — backs `FRAMEPARAM` (`0xB5`) for `0=mode`, `1=target`, `2=gas_limit`, `3=status`.

## Security Invariants (Formally Verified in Lean 4)

Every core invariant of `FrameTxState` is machine-checked in `spec/lean/EvmSpec/FrameTx.lean` (33 theorems, 0 `sorry`):

1. **Top-level `VERIFY` authority**: `applyApprove` rejects nested calls (`call_depth != 0`), non-`VERIFY` frames, invalid scopes (`scope > 2`), and spoofed executors (`executing_address != frame.target`).
2. **Sender-only execution approval**: Scopes `0` and `2` require `frame.target == tx.sender` so sponsors/paymasters cannot forge sender execution approval.
3. **Monotonicity & no double approval**: `execution_approved` and `payment_approved` latch once (`false -> true`); re-approving an already-set bit returns `error.InvalidOpcode`, and `payer` is immutable once set.
4. **`VERIFY` calldata masking**: `readFrameData(idx)` returns `&.{}` whenever `frames[idx].mode == .verify` and `idx != current_frame_index`, preventing later frames from inspecting secret signature material.

## Related Modules

- `src/instructions/handlers_frame.zig` — EVM opcode handlers (`0xAA`, `0xB0`–`0xB5`)
- `spec/lean/EvmSpec/FrameTx.lean` — Machine-checked Lean 4 specification
- `docs/src/pages/guides/post-quantum.mdx` — Post-quantum & EIP-8141 guide
