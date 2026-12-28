# Memory ownership

| Boundary | Evidence | Ownership and failure behavior |
|---|---|---|
| Bytecode jump destinations | [FUZZ] `src/bytecode.zig` | The bytecode view borrows its instructions. Analysis uses inline storage through 128 bytes, then allocates a bitset with the supplied allocator. A failed allocation leaves analysis pending. The parallel allocation-failure test compares the resulting bits with an independent instruction walk. |
| C/WASM transfer buffers | [ARG] `src/root_c.zig` | The host owns a successful nonempty allocation from evm_alloc. It must return the original pointer and length exactly once to evm_free. Zero-length allocations return null. |
| Bytecode replacement | [ARG] `src/root_c.zig` | evm_set_bytecode duplicates the input before releasing the old allocation. The caller can release the source after return, and an allocation failure preserves the previous code. |
| Execution handles | [ARG] `src/root_c.zig` | evm_destroy defers teardown while execution is in flight. destroyContext releases tracing, the EVM and result arenas, injected state, owned code and input buffers before destroying the handle. |
| EVMC output | [ARG] `src/evmc_exports.zig` | An owned nonempty output carries its release callback. The host must call it once with the original result so the allocator receives the same pointer and byte count. |
| Modular precompile input and output | [ARG] `src/precompiles/wasm_module.zig` | prepare resets the module arena. The caller writes into the new input buffer and copies successful output before preparing another invocation. |
| Precompile host copy | [ARG] `src/precompiles/wasm_host.zig` | execute checks the signed module result and gas charge before allocating destination storage. Positive output lengths are copied into a buffer owned by the result allocator. |
| Inspector events | [ARG] `src/inspector.zig` | Subscribers borrow event slices for the callback duration. A consumer retaining data after return must first copy that data into its own storage. |
| Retained traces and debugger recordings | [TEST] `src/oom_safety_test.zig` | Allocation-failure tests exercise partial inserts, eviction and teardown, including a failed TraceStore insert leaving the transaction index intact and recorder breakpoint serialization surfacing the allocator error. |
| Tracer output | [TEST] `src/oom_safety_test.zig` | Failure injection covers partially built access-list entries, nested CallTracer logs, snapshot rollback, and profiler result slices. Scenarios reclaim the returned allocations and check parked errors from infallible inspector callbacks. |
| Simulation overlays | [ARG] `src/simulation.zig` | StateOverlayHost owns its code arena. Simulation and access-list result types expose deinit separately so callers can release the result after the temporary overlay is gone. |

| Compiled instruction streams | [TEST] `src/compiled_code.zig` | compile transfers three independently allocated lists into CompiledCode. Its error cleanup owns each transferred slice immediately, including when a later transfer fails. An allocation-failure scenario includes a wide immediate and a jump destination. |
| Async input and call parameters | [ARG] `src/async_executor.zig`, `src/call_params.zig` | A suspended call may outlive host buffers. begin consumes the one-shot access list and duplicates inputs into transaction storage. CallParams.clone and deinit pair each owned payload with the allocator used for the clone. |
| Warm sets and checkpoints | [ARG] `src/access_list_manager.zig` | Address and slot maps own their backing storage. Checkpoints retain their insertion counts, so reverting a nested call removes newer entries without retaining pointers to map elements. The manager releases both maps. |
| Nested calls and creates | [ARG] `src/instructions/handlers_system.zig` | When the frame copies call input or initcode out of memory, a deferred free covers success and exceptional returns. Frame addresses and stack operands are values. |
| Block access recording | [ARG] `src/hardfork_hooks.zig` | Code-change records duplicate code bytes for retention. Clearing, rolling back or destroying the recorder must release the copies associated with discarded records. |
| State injection | [ARG] `src/storage_injector.zig` | LRU nodes own copied code bytes. Eviction destroys the node and releases the value. The injector releases its dirty maps and caches at teardown. |
| Signature and experimental precompile results | [ARG] `src/lean_sphincs.zig`, `src/pq_precompiles.zig` | The signing routine allocates its output using the caller's allocator and frees it on an error before return. A successful signature or an allocated precompile output transfers to the caller. |
| Allocation-failure latch | [FUZZ] `src/havoc_fuzz_test.zig` | `src/oom_latch.zig` wraps the allocator behind `Evm.allocator`, `arena` and `tx_arena`. A nested frame reports a failed allocation as a failed child, so each commit point checks the latch and rolls the transaction back with `OutOfMemory`. The fuzzer found a `CREATE` that otherwise succeeded with different gas. |
| Interpreter execution under allocation failure | [FUZZ] `src/havoc_fuzz_test.zig` | Generated programs run once per allocation index in two modes: that allocation and every later one refused, and only that allocation refused. The testing allocator reports any leak or double free from `Evm.init`, frame stack and memory growth, storage, warm sets, logs and nested calls. A run with an induced failure must fail. Four threads then run disjoint programs on separate `Evm` values and must match a sequential oracle. |
| Owned call results | [TEST] `src/call_result.zig` | Log copies release only initialized entries. Trace steps start with empty slices and own each copy as soon as it succeeds. Allocation-failure injection exercises the result constructor with nonempty logs and trace data. |

## Review coverage

The checker requires every inventoried scope to match a reviewed boundary below. Each pattern is relative to `src/`. More specific ownership and allocation-failure evidence appears in the table above. The pinned SMT suite in `verify/smt/` proves the index and size arithmetic these scopes rely on (stack indices, `memoryRange` casts, word alignment, limb splits). It does not prove ownership.

| File | Scope | Tier and evidence | Ownership contract |
|---|---|---|---|
| access_list_manager.zig | * | [FUZZ] `src/havoc_fuzz_test.zig` | The manager owns both insertion-ordered maps and releases them together. Checkpoints record lengths, so no retained pointer depends on map capacity. |
| async_executor.zig | * | [ARG] `src/async_executor.zig` | begin copies inputs needed after suspension into the transaction arena before the caller may replace its buffers. |
| bytecode.zig | * | [FUZZ] `src/bytecode.zig` | Bytecode borrows the code slice and owns only its optional heap bitset. Failed initialization leaves no allocated bitset to release. |
| call_params.zig | * | [ARG] `src/call_params.zig` | Each tagged variant clones its input or initcode through the supplied allocator. deinit selects the same variant when freeing the owned buffer. |
| call_result.zig | * | [TEST] `src/call_result.zig` | Owned results release their output, nested log payloads, trace fields and metadata with the allocator used to copy them. Borrowed results must be copied before the producer resets its arena. |
| compiled_code.zig | * | [TEST] `src/compiled_code.zig` | The compiler owns its intermediate lists until transfer to CompiledCode. The cache owns compiled entries and parks displaced entries until the transaction can release them. |
| debugger.zig | * | [TEST] `src/oom_safety_test.zig` | The recorder copies transient events into its timeline. DebugSession borrows the recorder and owns its breakpoint list. Destroy sessions before their recorder. |
| evm.zig | Evm.* | [FUZZ] `src/havoc_fuzz_test.zig` | The EVM owns transaction and persistent arenas, code-cache entries, and pending state. Checkpoints and async code views must be released before resetting their backing arena. Host and injector pointers are borrowed. |
| evm.zig | executeP256Verify | [TEST] `src/evm_test.zig` | Valid verification returns an allocator-owned success word. Invalid input returns an empty output and insufficient gas returns before copying. |
| evmc_adapter.zig | * | [TEST] `src/devtools_test.zig` | EVMC host callbacks borrow their context and foreign buffers for one call. Cached keys and values live in the bridge, whose deinit releases its collections. |
| evmc_exports.zig | * | [ARG] `src/evmc_exports.zig` | The VM instance belongs to the host until its destroy callback. HostProxy code copies use the execution arena. Output crossing the ABI must outlive it and carries a separate release callback. |
| evmc_frame.zig | invoke | [ARG] `src/evmc_frame.zig` | The host owns the child result. A deferred call runs its release callback, when present, on every return path. Nonempty call and revert data are copied into the transaction arena before release. Successful creation skips that copy. A failed copy sets the out-of-memory latch and returns an empty failure result. |
| flamegraph.zig | * | [TEST] `src/oom_safety_test.zig` | The collector owns samples and retained labels. Rendering builds temporary trees and sorted views whose lifetime ends independently of the sample map. |
| frame.zig | * | [FUZZ] `src/havoc_fuzz_test.zig` | Stack and linear memory belong to the frame's allocator. Growth invalidates borrowed backing pointers. getMemorySlice and readMemoryAlloc instead give the caller a copy using its supplied allocator. |
| hardfork_hooks.zig | * | [ARG] `src/hardfork_hooks.zig` | Recorders own copied code and per-event lists, and dispose of removed copies during rollback or teardown. OwnedLog takes separate copies of transfer topics and data. |
| inspector.zig | * | [ARG] `src/inspector.zig` | formatAlloc returns an independent allocated string for a recognized revert. Its caller owns that string and the input may then be released. |
| instructions/dispatcher.zig | * | [ARG] `src/instructions/dispatcher.zig` | The lexical create match dispatches the CREATE opcode to its handler. The dispatch table itself never takes ownership of a child frame. |
| instructions/handlers_log.zig | * | [FUZZ] `src/havoc_fuzz_test.zig` | Log data and topics are copied into transaction storage before appending the log. Inspector callback topic views expire on callback return. |
| instructions/handlers_system.zig | * | [FUZZ] `src/havoc_fuzz_test.zig` | Nested call input and create initcode copies have deferred cleanup. SELFDESTRUCT stores addresses by value in the transaction's state. |
| js_callbacks.zig | * | [ARG] `src/js_callbacks.zig` | Declares WASM host imports (`js_opcode_callback`, `js_precompile_callback`). Guest passes borrowed pointers valid only for the synchronous callback duration and retains no foreign allocations. |
| lean_sphincs.zig | * | [ARG] `src/lean_sphincs.zig` | sign allocates exactly the preset signature length. Error cleanup releases the buffer until successful return transfers ownership to the caller. |
| live_tracer.zig | * | [TEST] `src/oom_safety_test.zig` | SupplyTracer owns its record list. A failed record append must surface through the tracer error without counting the failed block. |
| oom_latch.zig | * | [FUZZ] `src/havoc_fuzz_test.zig` | The latch owns nothing. It forwards alloc, resize, remap and free to the allocator given to Evm.init and records a refused allocation so commit points roll back instead of committing. |
| pq_precompiles.zig | * | [ARG] `src/pq_precompiles.zig` | Successful NTT and signature verification results use the allocator passed into the precompile and return their output through the result slice. |
| precompiles/bls12_blst.zig | * | [ARG] `src/precompiles/bls12_blst.zig` | `Group.msm` allocates temporary affine, scalar and Pippenger scratch buffers with immediate `defer allocator.free` cleanup on all paths; outputs write into caller-supplied slices. |
| precompiles/dispatch.zig | * | [ARG] `src/precompiles/dispatch.zig` | Precompile executors allocate exact output buffers with `errdefer allocator.free` before fallible crypto calls and transfer ownership of the output slice to the caller on return. |
| precompiles/wasm_host.zig | * | [ARG] `src/precompiles/wasm_host.zig` | The synchronous host reads borrowed input and reports output length. execute allocates the destination in the calling module before copy_output writes into it. |
| precompiles/wasm_module.zig | * | [ARG] `src/precompiles/wasm_module.zig` | Each reactor owns an arena. prepare invalidates the previous input and result, and the host must copy successful output before the next prepare. |
| root_c.zig | * | [ARG] `src/root_c.zig` | The handle owns its EVM, persistent input copies, tracing caches and result arena. Callers retain their transfer buffers and supply lengths. Accessors that copy data may write only within the caller's buffer. |
| simulation.zig | * | [ARG] `src/simulation.zig` | The overlay borrows the base host and owns its code arena and changed state. Results that escape a run copy their output and logs and expose matching allocator-based cleanup. |
| storage.zig | * | [FUZZ] `src/havoc_fuzz_test.zig` | Persistent, original and transient slots store keys and values by value. Backing collections belong to Storage, while the external host and injector are borrowed. |
| storage_injector.zig | * | [ARG] `src/storage_injector.zig` | The LRU owns nodes and copied byte-slice values. Eviction and teardown release both. Dirty and baseline maps are owned by the injector and released together. |
| trace.zig | * | [TEST] `src/oom_safety_test.zig` | Trace entries own captured stack, memory and return data. Eviction releases entries, and JSON serialization and trace diffs must reclaim temporary allocations after errors. |
| trace_store.zig | * | [TEST] `src/oom_safety_test.zig` | The store owns each flattened entry and its indices. Failed insertion rolls back staged data. A filter result owns the slice of pointers and borrows the entries. |
| tracers.zig | * | [TEST] `src/oom_safety_test.zig` | Tracers retain copied event data until rollback or deinit. Returned access lists and opcode rankings have caller-owned allocations distinct from the tracer's working maps. |

## Production inventory

The checker compares lexical operation counts by scope and tracks exported functions, foreign imports and named C calling-convention callbacks. Rows below identify review sites. Evidence for individual ownership contracts appears above.

<!-- inventory begin -->
| Production file | Scope | Memory operations or ABI boundary |
|---|---|---|
| `src/access_list_manager.zig` | `AccessListManager.deinit` | deinit:4 |
| `src/access_list_manager.zig` | `AccessListManager.warmAddress` | append:1, getOrPut:1 |
| `src/access_list_manager.zig` | `AccessListManager.warmStorageSlot` | append:1, getOrPut:1 |
| `src/async_executor.zig` | `AsyncExecutor.begin` | dupe:2 |
| `src/bytecode.zig` | `Bytecode.deinit` | free:1 |
| `src/bytecode.zig` | `Bytecode.ensureAnalyzed` | alloc:1 |
| `src/call_params.zig` | `CallParams.clone` | dupe:6 |
| `src/call_params.zig` | `CallParams.deinit` | free:6 |
| `src/call_result.zig` | `CallResult.deinit` | deinit:1, free:8 |
| `src/call_result.zig` | `CallResult.deinitLogs` | free:3 |
| `src/call_result.zig` | `CallResult.deinitLogsSlice` | free:3 |
| `src/call_result.zig` | `CallResult.failure_with_error` | alloc:5, dupe:1 |
| `src/call_result.zig` | `CallResult.revert_with_data` | dupe:1 |
| `src/call_result.zig` | `CallResult.success_with_output` | dupe:1 |
| `src/call_result.zig` | `CallResult.toOwnedResult` | alloc:7, deinit:1, dupe:12, free:10 |
| `src/call_result.zig` | `ExecutionTrace.deinit` | deinit:1, free:1 |
| `src/call_result.zig` | `TraceStep.deinit` | free:5 |
| `src/compiled_code.zig` | `BlockAcc.emitMem` | append:1 |
| `src/compiled_code.zig` | `BlockAcc.openBlock` | append:1 |
| `src/compiled_code.zig` | `CodeCache.compileAndInsert` | deinit:1, dupe:1, ensureUnusedCapacity:1 |
| `src/compiled_code.zig` | `CodeCache.deinit` | deinit:3 |
| `src/compiled_code.zig` | `CodeCache.reclaimEvicted` | clearAndFree:1, deinit:1 |
| `src/compiled_code.zig` | `CompiledCode.deinit` | free:4 |
| `src/compiled_code.zig` | `compile` | append:32, deinit:5, ensureTotalCapacity:1, toOwnedSlice:3 |
| `src/debugger.zig` | `CallFrameRecord.deinit` | free:3 |
| `src/debugger.zig` | `DebugSession.addBreakpoint` | append:1 |
| `src/debugger.zig` | `DebugSession.deinit` | deinit:1 |
| `src/debugger.zig` | `DebugStep.deinit` | free:4 |
| `src/debugger.zig` | `ExecutionRecorder.deinit` | deinit:6 |
| `src/debugger.zig` | `ExecutionRecorder.enter` | dupe:1, ensureUnusedCapacity:2 |
| `src/debugger.zig` | `ExecutionRecorder.exit` | dupe:2, free:3 |
| `src/debugger.zig` | `ExecutionRecorder.fault` | dupe:1 |
| `src/debugger.zig` | `ExecutionRecorder.opcode` | dupe:3, ensureUnusedCapacity:1, free:3 |
| `src/debugger.zig` | `ExecutionRecorder.opcodeEnd` | dupe:1 |
| `src/debugger.zig` | `ExecutionRecorder.storageChange` | append:1 |
| `src/evm.zig` | `Evm.acquireChildFrame` | ensureTotalCapacity:1 |
| `src/evm.zig` | `Evm.deinit` | deinit:6 |
| `src/evm.zig` | `Evm.dumpStateChanges` | dupe:1, free:1 |
| `src/evm.zig` | `Evm.emitEthTransferLog` | append:1, dupe:2 |
| `src/evm.zig` | `Evm.finishInitCode` | dupe:1 |
| `src/evm.zig` | `Evm.freePendingStateChanges` | free:1 |
| `src/evm.zig` | `Evm.init` | ArenaAllocator:4 |
| `src/evm.zig` | `Evm.initTransactionStateInternal` | appendSlice:1, ensureTotalCapacity:1 |
| `src/evm.zig` | `Evm.inner_create` | create:1 |
| `src/evm.zig` | `Evm.installAsyncCodeView` | dupe:1, free:1, put:1 |
| `src/evm.zig` | `Evm.installCallCodeView` | put:1 |
| `src/evm.zig` | `Evm.markAsyncKnown` | append:1 |
| `src/evm.zig` | `Evm.markCreated` | getOrPut:1 |
| `src/evm.zig` | `Evm.markSelfDestructed` | getOrPut:1 |
| `src/evm.zig` | `Evm.observeStorage` | put:1 |
| `src/evm.zig` | `Evm.prepareStateChanges` | alloc:1 |
| `src/evm.zig` | `Evm.releaseAsyncCodeView` | free:1 |
| `src/evm.zig` | `Evm.releaseCheckpoint` | deinit:1 |
| `src/evm.zig` | `Evm.releaseChildFrame` | deinit:3, free:1 |
| `src/evm.zig` | `Evm.reserveFrames` | rawAlloc:1 |
| `src/evm.zig` | `Evm.revertToCheckpoint` | append:1, put:1 |
| `src/evm.zig` | `Evm.runPrecompile` | dupe:1 |
| `src/evm.zig` | `Evm.setBalanceWithSnapshot` | put:1 |
| `src/evm.zig` | `Evm.setCodeWithSnapshot` | dupe:2, free:1 |
| `src/evm.zig` | `Evm.setNonceWithSnapshot` | put:1 |
| `src/evm.zig` | `Evm.setStoragePrestate` | ensureUnusedCapacity:1, put:1 |
| `src/evm.zig` | `Evm.settleInnerCall` | dupe:1 |
| `src/evm.zig` | `Evm.supplyAsyncBalance` | put:1 |
| `src/evm.zig` | `Evm.supplyAsyncCode` | dupe:1, put:1 |
| `src/evm.zig` | `Evm.supplyAsyncNonce` | put:1 |
| `src/evm.zig` | `Evm.touchAccount` | append:1, getOrPut:1 |
| `src/evm.zig` | `Evm.writeBalanceRaw` | put:1 |
| `src/evm.zig` | `Evm.writeCodeRaw` | dupe:1, put:1 |
| `src/evm.zig` | `Evm.writeNonceRaw` | put:1 |
| `src/evm.zig` | `Evm.writeStorageRaw` | put:2 |
| `src/evm.zig` | `executeP256Verify` | dupe:1 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.accessAccountCb` | getOrPut:1 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.accessStorageCb` | getOrPut:1 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.deinit` | deinit:7, free:2 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.emitLogCb` | alloc:1, append:1, dupe:1, free:3 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.selfdestructCb` | getOrPut:1 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.setBlockHash` | put:1 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.setStorageCb` | put:1 |
| `src/evmc_adapter.zig` | `EvmcHostBridge.setTransientStorageCb` | put:1 |
| `src/evmc_adapter.zig` | `accessAccountCb` | ABI:1 |
| `src/evmc_adapter.zig` | `accessStorageCb` | ABI:1 |
| `src/evmc_adapter.zig` | `accountExistsCb` | ABI:1 |
| `src/evmc_adapter.zig` | `callCb` | ABI:1 |
| `src/evmc_adapter.zig` | `copyCodeCb` | ABI:1 |
| `src/evmc_adapter.zig` | `emitLogCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getBalanceCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getBlockHashCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getCodeHashCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getCodeSizeCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getStorageCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getTransientStorageCb` | ABI:1 |
| `src/evmc_adapter.zig` | `getTxContextCb` | ABI:1 |
| `src/evmc_adapter.zig` | `selfdestructCb` | ABI:1 |
| `src/evmc_adapter.zig` | `setStorageCb` | ABI:1 |
| `src/evmc_adapter.zig` | `setTransientStorageCb` | ABI:1 |
| `src/evmc_exports.zig` | `<module>` | DebugAllocator:1 |
| `src/evmc_exports.zig` | `HostProxy.getCode` | alloc:1, put:1 |
| `src/evmc_exports.zig` | `HostProxy.setBalance` | put:1 |
| `src/evmc_exports.zig` | `HostProxy.setCode` | dupe:1, put:1 |
| `src/evmc_exports.zig` | `HostProxy.setNonce` | put:1 |
| `src/evmc_exports.zig` | `destroyCb` | ABI:1, destroy:1 |
| `src/evmc_exports.zig` | `evmc_create_guillotine_mini` | ABI:1, create:1 |
| `src/evmc_exports.zig` | `executeCb` | ABI:1, ArenaAllocator:1, deinit:2 |
| `src/evmc_exports.zig` | `getCapabilitiesCb` | ABI:1 |
| `src/evmc_exports.zig` | `releaseResultCb` | ABI:1, free:1 |
| `src/evmc_exports.zig` | `setOptionCb` | ABI:1 |
| `src/evmc_exports.zig` | `toEvmcResult` | dupe:1 |
| `src/evmc_frame.zig` | `invoke` | dupe:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.TreeNode.getOrCreateChild` | append:1, create:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.addSample` | dupe:1, free:1, put:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.appendHexBytes` | ensureUnusedCapacity:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.buildSvgTree` | create:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.deinit` | deinit:1, free:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.enter` | append:2, appendSlice:1, deinit:1, free:1, toOwnedSlice:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.exit` | free:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.formatFrameLabel` | append:2, appendSlice:3 |
| `src/flamegraph.zig` | `FlamegraphCollector.freeSampleMap` | deinit:1, free:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.opcodeEnd` | alloc:1, free:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.sortedSamples` | deinit:1, ensureTotalCapacity:1, toOwnedSlice:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.writeFoldedStacks` | free:1 |
| `src/flamegraph.zig` | `FlamegraphCollector.writeSvg` | ArenaAllocator:1, deinit:1 |
| `src/frame.zig` | `Frame.deinit` | deinit:3, free:1 |
| `src/frame.zig` | `Frame.discardPendingTraceEntry` | deinit:1 |
| `src/frame.zig` | `Frame.ensureStackCapCold` | ensureTotalCapacityPrecise:1 |
| `src/frame.zig` | `Frame.getMemorySlice` | alloc:1 |
| `src/frame.zig` | `Frame.growMemoryBytes` | resize:1 |
| `src/frame.zig` | `Frame.growStackCold` | ensureTotalCapacityPrecise:1 |
| `src/frame.zig` | `Frame.init` | deinit:1 |
| `src/frame.zig` | `Frame.initLazy` | deinit:1, ensureTotalCapacity:1 |
| `src/frame.zig` | `Frame.pushStack` | append:1 |
| `src/frame.zig` | `Frame.readMemoryAlloc` | alloc:1 |
| `src/frame.zig` | `Frame.stepObserved` | free:2 |
| `src/frame.zig` | `Frame.traceStorage` | append:1, deinit:1, toOwnedSlice:1 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.clear` | free:1 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.deinit` | deinit:6, free:1 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.recordAddressAccess` | append:1 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.recordBalanceChange` | append:2 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.recordCodeChange` | append:2, dupe:1, free:1 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.recordNonceChange` | append:2 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.recordStorageRead` | append:2 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.recordStorageWrite` | append:2 |
| `src/hardfork_hooks.zig` | `block_access_list.BalRecorder.rollback` | ensureUnusedCapacity:1, free:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.deinit` | deinit:1, free:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.recordAddressAccess` | append:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.recordBalanceChange` | append:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.recordCodeChange` | append:1, dupe:1, free:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.recordNonceChange` | append:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.recordStorageRead` | append:1 |
| `src/hardfork_hooks.zig` | `block_access_list.ListRecorder.recordStorageWrite` | append:1 |
| `src/hardfork_hooks.zig` | `eth_transfer_log.OwnedLog.deinit` | free:2 |
| `src/hardfork_hooks.zig` | `eth_transfer_log.SystemLog.toOwned` | dupe:2, free:1 |
| `src/inspector.zig` | `RevertDecoder.formatAlloc` | dupe:1 |
| `src/instructions/dispatcher.zig` | `DispatcherWithConfig.execute` | create:1 |
| `src/instructions/dispatcher.zig` | `DispatcherWithConfig.executeSlow` | create:1 |
| `src/instructions/handlers_log.zig` | `HandlersWithConfig.log` | append:1, dupe:1 |
| `src/instructions/handlers_system.zig` | `HandlersWithConfig.callCommon` | free:1 |
| `src/instructions/handlers_system.zig` | `HandlersWithConfig.createCommon` | free:1 |
| `src/instructions/handlers_system.zig` | `HandlersWithConfig.prepareCreate` | free:1 |
| `src/instructions/handlers_system.zig` | `HandlersWithConfig.selfdestruct` | put:2 |
| `src/js_callbacks.zig` | `js_opcode_callback` | ABI:1 |
| `src/js_callbacks.zig` | `js_precompile_callback` | ABI:1 |
| `src/lean_sphincs.zig` | `sign` | alloc:1, free:1 |
| `src/live_tracer.zig` | `SupplyTracer.deinit` | deinit:1 |
| `src/live_tracer.zig` | `SupplyTracer.onBlockEnd` | ensureUnusedCapacity:1 |
| `src/live_tracer.zig` | `SupplyTracer.onGenesisBlock` | ensureUnusedCapacity:1 |
| `src/oom_latch.zig` | `OomLatch.alloc` | rawAlloc:1 |
| `src/oom_latch.zig` | `OomLatch.free` | rawFree:1 |
| `src/pq_precompiles.zig` | `executeLeanSphincs` | alloc:1 |
| `src/pq_precompiles.zig` | `executeNtt` | alloc:1 |
| `src/precompiles/bls12_blst.zig` | `Group.msm` | alloc:3, free:3 |
| `src/precompiles/dispatch.zig` | `bls12_g1_add.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `bls12_g1_msm.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `bls12_g2_add.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `bls12_g2_msm.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `bls12_map_fp2_to_g2.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `bls12_map_fp_to_g1.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `bls12_pairing.execute` | alloc:1, free:1 |
| `src/precompiles/dispatch.zig` | `ecrecover.execute` | alloc:3 |
| `src/precompiles/dispatch.zig` | `point_evaluation.execute` | alloc:1 |
| `src/precompiles/wasm_host.zig` | `copy_output` | ABI:1 |
| `src/precompiles/wasm_host.zig` | `execute` | alloc:1 |
| `src/precompiles/wasm_host.zig` | `run` | ABI:1 |
| `src/precompiles/wasm_module.zig` | `<module>` | ArenaAllocator:1, wasm_allocator:1 |
| `src/precompiles/wasm_module.zig` | `address` | ABI:1 |
| `src/precompiles/wasm_module.zig` | `execute` | ABI:1, free:1, wasm_allocator:1 |
| `src/precompiles/wasm_module.zig` | `gas_used` | ABI:1 |
| `src/precompiles/wasm_module.zig` | `output_ptr` | ABI:1 |
| `src/precompiles/wasm_module.zig` | `prepare` | ABI:1, alloc:1, free:2, wasm_allocator:1 |
| `src/root_c.zig` | `<module>` | DebugAllocator:1, wasm_allocator:1 |
| `src/root_c.zig` | `ExecutionContext.BufferWriter.deinit` | deinit:1 |
| `src/root_c.zig` | `ExecutionContext.BufferWriter.drain` | appendSlice:2 |
| `src/root_c.zig` | `ExecutionContext.BufferWriter.toOwnedSlice` | toOwnedSlice:1 |
| `src/root_c.zig` | `ExecutionContext.clearTracing` | deinit:4, free:1 |
| `src/root_c.zig` | `ExecutionContext.tracePayload` | deinit:1, toOwnedSlice:1 |
| `src/root_c.zig` | `buildAccessList` | alloc:1, append:1, deinit:2, free:2, toOwnedSlice:1 |
| `src/root_c.zig` | `buildAccessList.findOrAdd.call` | append:1 |
| `src/root_c.zig` | `destroyContext` | deinit:4, destroy:3, free:6 |
| `src/root_c.zig` | `evm_alloc` | ABI:1, alignedAlloc:1 |
| `src/root_c.zig` | `evm_call_ffi` | ABI:1 |
| `src/root_c.zig` | `evm_continue_ffi` | ABI:1 |
| `src/root_c.zig` | `evm_create` | ABI:1, ArenaAllocator:1, create:2, destroy:3 |
| `src/root_c.zig` | `evm_decode_revert_json` | ABI:1 |
| `src/root_c.zig` | `evm_decode_revert_json_len` | ABI:1 |
| `src/root_c.zig` | `evm_destroy` | ABI:1 |
| `src/root_c.zig` | `evm_disable_tracing` | ABI:1 |
| `src/root_c.zig` | `evm_enable_access_list_tracker` | ABI:1 |
| `src/root_c.zig` | `evm_enable_call_tracer` | ABI:1 |
| `src/root_c.zig` | `evm_enable_flamegraph` | ABI:1 |
| `src/root_c.zig` | `evm_enable_storage_injector` | ABI:1, create:1, destroy:1 |
| `src/root_c.zig` | `evm_enable_tracing` | ABI:1 |
| `src/root_c.zig` | `evm_execute` | ABI:1 |
| `src/root_c.zig` | `evm_free` | ABI:1, free:1 |
| `src/root_c.zig` | `evm_get_access_list_json` | ABI:1 |
| `src/root_c.zig` | `evm_get_access_list_json_len` | ABI:1 |
| `src/root_c.zig` | `evm_get_call_trace_json` | ABI:1 |
| `src/root_c.zig` | `evm_get_call_trace_json_len` | ABI:1 |
| `src/root_c.zig` | `evm_get_flamegraph_folded` | ABI:1 |
| `src/root_c.zig` | `evm_get_flamegraph_folded_len` | ABI:1 |
| `src/root_c.zig` | `evm_get_flamegraph_svg` | ABI:1 |
| `src/root_c.zig` | `evm_get_flamegraph_svg_len` | ABI:1 |
| `src/root_c.zig` | `evm_get_gas_refund` | ABI:1 |
| `src/root_c.zig` | `evm_get_gas_remaining` | ABI:1 |
| `src/root_c.zig` | `evm_get_gas_used` | ABI:1 |
| `src/root_c.zig` | `evm_get_log` | ABI:1 |
| `src/root_c.zig` | `evm_get_log_count` | ABI:1 |
| `src/root_c.zig` | `evm_get_output` | ABI:1 |
| `src/root_c.zig` | `evm_get_output_len` | ABI:1 |
| `src/root_c.zig` | `evm_get_state_changes` | ABI:1 |
| `src/root_c.zig` | `evm_get_state_changes_len` | ABI:1 |
| `src/root_c.zig` | `evm_get_storage` | ABI:1 |
| `src/root_c.zig` | `evm_get_storage_change` | ABI:1 |
| `src/root_c.zig` | `evm_get_storage_change_count` | ABI:1 |
| `src/root_c.zig` | `evm_get_trace_json` | ABI:1 |
| `src/root_c.zig` | `evm_get_trace_json_len` | ABI:1 |
| `src/root_c.zig` | `evm_is_success` | ABI:1 |
| `src/root_c.zig` | `evm_set_access_list_addresses` | ABI:1, alloc:1, free:2 |
| `src/root_c.zig` | `evm_set_access_list_storage_keys` | ABI:1, alloc:1, free:2 |
| `src/root_c.zig` | `evm_set_balance` | ABI:1, put:1 |
| `src/root_c.zig` | `evm_set_blob_hashes` | ABI:1, alloc:1, free:2 |
| `src/root_c.zig` | `evm_set_blockchain_context` | ABI:1 |
| `src/root_c.zig` | `evm_set_bytecode` | ABI:1, dupe:1, free:1 |
| `src/root_c.zig` | `evm_set_code` | ABI:1, dupe:1, ensureUnusedCapacity:1, free:3, put:1 |
| `src/root_c.zig` | `evm_set_execution_context` | ABI:1, dupe:1, free:1 |
| `src/root_c.zig` | `evm_set_gas_price` | ABI:1 |
| `src/root_c.zig` | `evm_set_js_opcode_callbacks_enabled` | ABI:1 |
| `src/root_c.zig` | `evm_set_nonce` | ABI:1, put:1 |
| `src/root_c.zig` | `evm_set_origin` | ABI:1 |
| `src/root_c.zig` | `evm_set_storage` | ABI:1 |
| `src/root_c.zig` | `freeAccessList` | free:2 |
| `src/simulation.zig` | `AccessListResult.deinit` | free:1 |
| `src/simulation.zig` | `AuthorizationTuple.signingHash` | free:3 |
| `src/simulation.zig` | `EstimateGasOutcome.deinit` | free:3 |
| `src/simulation.zig` | `SimulateV1Result.deinit` | free:1 |
| `src/simulation.zig` | `SimulationCallResult.deinit` | free:3 |
| `src/simulation.zig` | `StateOverlayHost.applyOverrides` | dupe:1 |
| `src/simulation.zig` | `StateOverlayHost.deinit` | deinit:4 |
| `src/simulation.zig` | `StateOverlayHost.dropSlots` | append:1, deinit:1, ensureUnusedCapacity:1 |
| `src/simulation.zig` | `StateOverlayHost.init` | ArenaAllocator:1 |
| `src/simulation.zig` | `StateOverlayHost.mutAccount` | ensureUnusedCapacity:1, getOrPut:1 |
| `src/simulation.zig` | `StateOverlayHost.putSlot` | ensureUnusedCapacity:1, getOrPut:1 |
| `src/simulation.zig` | `StateOverlayHost.setCode` | dupe:1 |
| `src/simulation.zig` | `TraceSession.deinit` | deinit:2, destroy:1 |
| `src/simulation.zig` | `TraceSession.init` | append:2, create:1, deinit:1, destroy:1 |
| `src/simulation.zig` | `TracedRun.deinit` | deinit:2 |
| `src/simulation.zig` | `TracerInstance.create` | create:1 |
| `src/simulation.zig` | `TracerInstance.destroy` | deinit:1, destroy:1 |
| `src/simulation.zig` | `TransferTracer.deinit` | deinit:2 |
| `src/simulation.zig` | `TransferTracer.finish` | toOwnedSlice:1 |
| `src/simulation.zig` | `TransferTracer.onEnter` | append:1 |
| `src/simulation.zig` | `TransferTracer.pushOrFail` | dupe:2, ensureUnusedCapacity:1, free:1 |
| `src/simulation.zig` | `TransferTracer.truncate` | free:2 |
| `src/simulation.zig` | `applyAuthorizations` | alloc:1 |
| `src/simulation.zig` | `boxed` | create:1 |
| `src/simulation.zig` | `cloneInputList` | alloc:1, dupe:1, free:2 |
| `src/simulation.zig` | `copyLogs` | alloc:2, dupe:1, free:1 |
| `src/simulation.zig` | `copyResult` | dupe:2, free:2 |
| `src/simulation.zig` | `createAccessList` | alloc:1, deinit:2, dupe:1, free:1 |
| `src/simulation.zig` | `estimateGas` | deinit:1 |
| `src/simulation.zig` | `estimateGasDetailed` | deinit:2, dupe:3, free:1 |
| `src/simulation.zig` | `executeOnOverlay` | deinit:1 |
| `src/simulation.zig` | `fillPrestate` | dupe:1 |
| `src/simulation.zig` | `freeBlockCalls` | free:1 |
| `src/simulation.zig` | `freeCallContents` | free:2 |
| `src/simulation.zig` | `freeLogs` | free:3 |
| `src/simulation.zig` | `invalidCall` | alloc:2, dupe:1, free:2 |
| `src/simulation.zig` | `revertMessage` | allocPrint:1, dupe:1 |
| `src/simulation.zig` | `runTraced` | deinit:3 |
| `src/simulation.zig` | `simulateCall` | deinit:1 |
| `src/simulation.zig` | `simulateOne` | deinit:2, free:2 |
| `src/simulation.zig` | `simulateV1` | alloc:1, deinit:2, ensureTotalCapacity:1, free:1, toOwnedSlice:1 |
| `src/simulation.zig` | `succeedsAt` | deinit:1 |
| `src/simulation.zig` | `traceCallJson` | append:2, deinit:3, toOwnedSlice:1 |
| `src/simulation.zig` | `traceCallParityJson` | deinit:2, toOwnedSlice:1 |
| `src/simulation.zig` | `writeParityStateDiff` | append:1, deinit:1, dupe:1, free:1 |
| `src/storage.zig` | `Storage.deinit` | deinit:5 |
| `src/storage.zig` | `Storage.ensureSlotLoaded` | put:1 |
| `src/storage.zig` | `Storage.put_in_cache` | put:2 |
| `src/storage.zig` | `Storage.set` | ensureUnusedCapacity:3, put:2 |
| `src/storage.zig` | `Storage.set_transient` | ensureUnusedCapacity:1, put:1 |
| `src/storage.zig` | `UndoLog.deinit` | deinit:1 |
| `src/storage.zig` | `UndoLog.push` | append:1 |
| `src/storage_injector.zig` | `ListWriter.writeAll` | appendSlice:1 |
| `src/storage_injector.zig` | `LruCache.deinit` | deinit:1 |
| `src/storage_injector.zig` | `LruCache.destroyNodes` | destroy:1 |
| `src/storage_injector.zig` | `LruCache.evictLru` | destroy:1 |
| `src/storage_injector.zig` | `LruCache.freeValue` | free:1 |
| `src/storage_injector.zig` | `LruCache.put` | create:1, dupe:1, ensureUnusedCapacity:1 |
| `src/storage_injector.zig` | `StorageInjector.cacheBalance` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.cacheCode` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.cacheNonce` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.cacheStorage` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.captureBaseline` | put:3 |
| `src/storage_injector.zig` | `StorageInjector.commitStorageWrite` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.deinit` | deinit:11 |
| `src/storage_injector.zig` | `StorageInjector.dumpChanges` | deinit:1, toOwnedSlice:1 |
| `src/storage_injector.zig` | `StorageInjector.markBalanceDirty` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.markCodeDirty` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.markNonceDirty` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.markStorageDirty` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.noteBaselineBalance` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.noteBaselineCode` | put:1 |
| `src/storage_injector.zig` | `StorageInjector.noteBaselineNonce` | put:1 |
| `src/storage_injector.zig` | `TestAccounts.deinit` | deinit:5 |
| `src/trace.zig` | `TraceDiff.compare` | dupe:2 |
| `src/trace.zig` | `TraceDiff.deinit` | free:1 |
| `src/trace.zig` | `TraceEntry.allocHexBytes` | alloc:1 |
| `src/trace.zig` | `TraceEntry.deinit` | free:6 |
| `src/trace.zig` | `TraceEntry.toJson` | allocPrint:2, append:1, dupe:5, put:16 |
| `src/trace.zig` | `Tracer.capture` | append:1, deinit:2, dupe:6 |
| `src/trace.zig` | `Tracer.deinit` | deinit:2 |
| `src/trace.zig` | `Tracer.finishStep` | free:1 |
| `src/trace.zig` | `Tracer.toJson` | append:1 |
| `src/trace_store.zig` | `StoredTraceEntry.destroy` | destroy:1, free:5 |
| `src/trace_store.zig` | `TraceStore.clear` | deinit:3, destroy:1 |
| `src/trace_store.zig` | `TraceStore.cloneFrameEntry` | create:1, destroy:1, dupe:5, free:5 |
| `src/trace_store.zig` | `TraceStore.deinit` | deinit:4 |
| `src/trace_store.zig` | `TraceStore.evictBlock` | deinit:1, destroy:1 |
| `src/trace_store.zig` | `TraceStore.evictOldestEntryInBlock` | deinit:1 |
| `src/trace_store.zig` | `TraceStore.filter` | alloc:7, append:3, deinit:1 |
| `src/trace_store.zig` | `TraceStore.flattenFrame` | append:2, destroy:1 |
| `src/trace_store.zig` | `TraceStore.insertEntry` | deinit:3, ensureUnusedCapacity:4, getOrPut:3 |
| `src/trace_store.zig` | `TraceStore.recordCallTrace` | deinit:3, destroy:1 |
| `src/trace_store.zig` | `TraceStore.removeEntry` | deinit:1, destroy:1 |
| `src/trace_store.zig` | `TraceStore.removeFromAddrIndex` | deinit:1 |
| `src/tracers.zig` | `AccessListInspector.access` | put:2 |
| `src/tracers.zig` | `AccessListInspector.deinit` | deinit:3 |
| `src/tracers.zig` | `AccessListInspector.exit` | put:1 |
| `src/tracers.zig` | `AccessListInspector.toOwnedEntries` | alloc:3, deinit:2, ensureTotalCapacity:1, free:3, put:2, toOwnedSlice:1 |
| `src/tracers.zig` | `CallFrame.destroy` | deinit:2, destroy:2, free:6 |
| `src/tracers.zig` | `CallTracer.addFrame` | create:1, destroy:2, dupe:1, ensureUnusedCapacity:2 |
| `src/tracers.zig` | `CallTracer.deinit` | deinit:1, destroy:1 |
| `src/tracers.zig` | `CallTracer.exit` | dupe:2 |
| `src/tracers.zig` | `CallTracer.log` | dupe:2, ensureUnusedCapacity:1, free:1 |
| `src/tracers.zig` | `CallTracer.writeFlatFrame` | append:1 |
| `src/tracers.zig` | `CallTracer.writeFlatJson` | deinit:1 |
| `src/tracers.zig` | `CoverageInspector.deinit` | deinit:5 |
| `src/tracers.zig` | `CoverageInspector.enter` | append:1, put:1 |
| `src/tracers.zig` | `CoverageInspector.opcode` | getOrPut:2 |
| `src/tracers.zig` | `CoverageInspector.recordBranch` | getOrPut:1 |
| `src/tracers.zig` | `CoverageInspector.writeJson` | append:3, deinit:3, dupe:1, free:1 |
| `src/tracers.zig` | `FourByteTracer.deinit` | deinit:1 |
| `src/tracers.zig` | `FourByteTracer.enter` | getOrPut:1 |
| `src/tracers.zig` | `FourByteTracer.writeJson` | alloc:1, free:1 |
| `src/tracers.zig` | `GasProfiler.deinit` | deinit:2 |
| `src/tracers.zig` | `GasProfiler.enter` | append:1, ensureUnusedCapacity:1 |
| `src/tracers.zig` | `GasProfiler.topOpcodes` | append:1, deinit:1, toOwnedSlice:1 |
| `src/tracers.zig` | `PrestateTracer.AccountState.deinit` | deinit:1, free:1 |
| `src/tracers.zig` | `PrestateTracer.codeChange` | dupe:2, free:1 |
| `src/tracers.zig` | `PrestateTracer.commitAll` | free:1 |
| `src/tracers.zig` | `PrestateTracer.deinit` | deinit:5 |
| `src/tracers.zig` | `PrestateTracer.enter` | append:1 |
| `src/tracers.zig` | `PrestateTracer.recordPreCode` | dupe:1 |
| `src/tracers.zig` | `PrestateTracer.reserveUndo` | ensureUnusedCapacity:1 |
| `src/tracers.zig` | `PrestateTracer.rollbackTo` | free:1 |
| `src/tracers.zig` | `PrestateTracer.storageChange` | getOrPut:2 |
| `src/tracers.zig` | `PrestateTracer.touch` | getOrPut:1 |
| `src/tracers.zig` | `PrestateTracer.writeAccount` | dupe:1, free:1 |
| `src/tracers.zig` | `PrestateTracer.writeJson` | dupe:1, free:1 |
| `src/tracers.zig` | `freeAccessListEntries` | free:2 |
<!-- inventory end -->
