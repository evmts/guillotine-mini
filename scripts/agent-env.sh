#!/usr/bin/env bash
# Zero-friction Agent environment bootstrap & doctor for guillotine-mini (Zig 0.17.1).
set -euo pipefail

PINNED_ZIG="0.17.1"

_prepend_if_dir() {
  local dir="$1"
  if [ -d "$dir" ]; then
    case ":${PATH:-}:" in
      *":$dir:"*) ;;
      *) export PATH="$dir:${PATH:-}" ;;
    esac
  fi
}

for zcand in \
  "$HOME/.local/share/mise/installs/zig/$PINNED_ZIG/bin" \
  "$HOME/.zvm/$PINNED_ZIG" \
  "$HOME/zig-$PINNED_ZIG"; do
  if [ -x "$zcand/zig" ] && [ "$("$zcand/zig" version 2>/dev/null || true)" = "$PINNED_ZIG" ]; then
    _prepend_if_dir "$zcand"
    break
  fi
done

for extra in "$HOME/.local/bin" "$HOME/.cargo/bin" "$HOME/.bun/bin" "$HOME/.elan/bin" "/opt/homebrew/opt/llvm/bin" "/opt/homebrew/opt/llvm@20/bin" "/opt/homebrew/bin"; do
  _prepend_if_dir "$extra"
done

export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$HOME/.cache/zig}"
if [ -z "${SDKROOT:-}" ] && [ "$(uname -s)" = "Darwin" ] && command -v xcrun >/dev/null 2>&1; then
  SDKROOT="$(xcrun --show-sdk-path 2>/dev/null || true)"
  if [ -n "$SDKROOT" ]; then export SDKROOT; fi
fi

if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0; fi

if [ "${1:-}" = "--doctor" ] || [ $# -eq 0 ]; then
  zig_path="$(command -v zig 2>/dev/null || echo missing)"
  zig_ver="$(zig version 2>/dev/null || echo missing)"
  smthrs_ver="$(smthrs --version 2>/dev/null || echo missing)"
  mca_path="$(command -v llvm-mca 2>/dev/null || echo missing)"
  cat <<EOF
{
  "repo": "evmts/guillotine-mini",
  "pinned_zig": "$PINNED_ZIG",
  "zig_path": "$zig_path",
  "zig_version": "$zig_ver",
  "zig_match": $([ "$zig_ver" = "$PINNED_ZIG" ] && echo true || echo false),
  "smthrs_version": "$smthrs_ver",
  "llvm_mca": "$mca_path",
  "arch": "$(uname -m)",
  "os": "$(uname -s)"
}
EOF
  exit 0
fi

if [ "${1:-}" = "--" ]; then shift; fi
exec "$@"
