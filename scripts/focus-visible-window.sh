#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE_FILE="${SCRIPT_DIR}/focus-visible-window.m"
STATE_DIR="${TMPDIR:-/tmp}/aerospace-focus-visible-window"
BINARY_FILE="${STATE_DIR}/focus-visible-window"
LOCK_FILE="${STATE_DIR}/lock"
LOG_FILE="${STATE_DIR}/focus-visible-window.log"

AEROSPACE_BIN="${AEROSPACE_BIN:-}"
if [[ -z "$AEROSPACE_BIN" ]]; then
  AEROSPACE_BIN="$(command -v aerospace || true)"
fi
if [[ -z "$AEROSPACE_BIN" && -x "/opt/homebrew/bin/aerospace" ]]; then
  AEROSPACE_BIN="/opt/homebrew/bin/aerospace"
elif [[ -z "$AEROSPACE_BIN" && -x "/usr/local/bin/aerospace" ]]; then
  AEROSPACE_BIN="/usr/local/bin/aerospace"
fi
if [[ -z "$AEROSPACE_BIN" ]]; then
  exit 0
fi

mkdir -p "$STATE_DIR"

if [[ ! -x "$BINARY_FILE" || "$SOURCE_FILE" -nt "$BINARY_FILE" ]]; then
  TEMP_BINARY="${BINARY_FILE}.new.$$"
  if ! /usr/bin/xcrun clang -fobjc-arc -O2 -fmodules-cache-path="${STATE_DIR}/module-cache" -framework AppKit -framework CoreGraphics "$SOURCE_FILE" -o "$TEMP_BINARY" >>"$LOG_FILE" 2>&1; then
    rm -f "$TEMP_BINARY"
    exit 0
  fi
  mv "$TEMP_BINARY" "$BINARY_FILE"
fi

if [[ "${1:-}" == "--print-target" ]]; then
  exec "$BINARY_FILE" "$AEROSPACE_BIN" --print-target
fi

exec "$BINARY_FILE" "$AEROSPACE_BIN" --lock-file "$LOCK_FILE" >>"$LOG_FILE" 2>&1
