# js_callbacks.zig

Lightweight WebAssembly host callback bridge for optional JS custom opcode and precompile hooks.

Separating these `extern "env"` bindings from `src/root_c.zig` keeps `src/evm.zig` and `src/frame.zig` decoupled from the C ABI wrapper so native and embedded WASM consumers do not accidentally compile the 51 `evm_*` exports or a second `Evm` instantiation.
