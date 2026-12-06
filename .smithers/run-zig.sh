#!/bin/sh
# Run zig under a machine-wide lock. Voltaire's blst step runs ./build.sh in
# its shared source tree on every build, so concurrent `zig build` processes
# (parallel smthrs targets, or two checkouts sharing ../voltaire) delete each
# other's objects. Drop this wrapper once Voltaire stops building blst in-tree.
set -eu

lock="${TMPDIR:-/tmp}/guillotine-mini-zig.lock"
while ! mkdir "$lock" 2>/dev/null; do
  holder=$(cat "$lock/pid" 2>/dev/null || true)
  if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then
    rm -rf "$lock"
    continue
  fi
  sleep 1
done
echo $$ > "$lock/pid"
trap 'rm -rf "$lock"' EXIT
trap 'exit 130' INT TERM

# Resolve Zig 0.15.2 reliably across macOS (mise/zvm) and Linux hosts
if [ -n "${ZIG_BIN:-}" ] && [ -x "${ZIG_BIN}" ]; then
  zig_cmd="$ZIG_BIN"
elif [ -x "$HOME/.local/share/mise/installs/zig/0.15.2/bin/zig" ]; then
  zig_cmd="$HOME/.local/share/mise/installs/zig/0.15.2/bin/zig"
elif [ -x "$HOME/zig-0.15.2/zig" ]; then
  zig_cmd="$HOME/zig-0.15.2/zig"
elif [ -x "$HOME/.zvm/0.15.2/zig" ]; then
  zig_cmd="$HOME/.zvm/0.15.2/zig"
else
  zig_cmd="zig"
fi

"$zig_cmd" "$@"
