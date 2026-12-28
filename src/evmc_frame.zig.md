# EVMC message execution

The [shared-library entry point](evmc_exports.zig) installs one borrowed
host interface, context and message depth for each `execute` call. Only the
EVMC build enables this path. The ordinary Zig, C and WASM transaction
runners own their local access lists and message trees.

The [ABI 12 client](https://github.com/ethereum/evmc/blob/v12.1.0/include/evmc/evmc.h)
owns the transaction. It supplies account and slot warmth, transient state
and valid historical hashes. The VM checks fork gates, static mode, block
range, available balance and gas before making effectful callbacks. SSTORE and
the account and slot access callbacks are exceptions: the host's answer sets
the price, so the VM can run out of gas after the call. The client snapshots
its state before each message and reverts it on failure. This includes storage
and transient writes, warmth, logs and any effects of children whose parent
later reverts. Clear transient storage at the transaction boundary.

For a child message the VM sends the resolved code address separately from
the account whose storage is in use. The client handles the value transfer
and executes a child of its choice. The VM copies return or revert data into
its transaction arena before releasing the client's result. A successful
child creation supplies an address. Its runtime bytecode stays with the
client. For SELFDESTRUCT the client moves the balance and decides whether
the account qualifies for deletion under
[EIP-6780](https://eips.ethereum.org/EIPS/eip-6780).

See [the conformance harness](../test/evmc/README.md) for the separate
contract used when the client passes a CREATE message into the VM.
