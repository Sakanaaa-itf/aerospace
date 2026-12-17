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
  if [[ "${1:-}" == "--restart" ]]; then
    echo "AeroSpace CLI が見つかりません。" >&2
    exit 1
  fi
  exit 0
fi

mkdir -p "$STATE_DIR"

if [[ ! -x "$BINARY_FILE" || "$SOURCE_FILE" -nt "$BINARY_FILE" ]]; then
  TEMP_BINARY="${BINARY_FILE}.new.$$"
  if ! /usr/bin/xcrun clang -fobjc-arc -O2 -fmodules-cache-path="${STATE_DIR}/module-cache" -framework AppKit -framework ApplicationServices -framework CoreGraphics "$SOURCE_FILE" -o "$TEMP_BINARY" >>"$LOG_FILE" 2>&1; then
    rm -f "$TEMP_BINARY"
    if [[ "${1:-}" == "--restart" ]]; then
      echo "ビルドに失敗しました。$LOG_FILE を確認してください。" >&2
      exit 1
    fi
    exit 0
  fi
  mv "$TEMP_BINARY" "$BINARY_FILE"
fi

case "${1:-}" in
  --restart)
    # Keep the current monitor running if this session cannot reach AeroSpace.
    "$AEROSPACE_BIN" list-monitors --format '%{monitor-id}' >/dev/null
    monitor_pids() {
      /usr/sbin/lsof -nP -t -a -c '/^focus-visible-window$/' "$LOCK_FILE" 2>/dev/null || true
    }
    current_pid="$(monitor_pids)"
    /usr/bin/nohup "$BINARY_FILE" "$AEROSPACE_BIN" --lock-file "$LOCK_FILE" --wait-for-lock </dev/null >>"$LOG_FILE" 2>&1 &
    new_pid=$!
    for ((attempt=0; attempt<30; attempt++)); do
      /bin/sleep 0.1
      kill -0 "$new_pid" 2>/dev/null || break
      holders="$(monitor_pids)"
      if [[ "$holders" == "$new_pid" ]]; then
        echo "フォーカス用ヘルパーを起動しました。PID $new_pid"
        exit 0
      fi
      # The new monitor opens the lock only after it has initialized its event handlers.
      if [[ "$current_pid" =~ ^[1-9][0-9]*$ ]] &&
         [[ "$holders" == "$current_pid"$'\n'"$new_pid" || "$holders" == "$new_pid"$'\n'"$current_pid" ]]; then
        kill -TERM "$current_pid" 2>/dev/null || true
        current_pid=""
      fi
    done
    echo "ヘルパーの起動を確認できません。$LOG_FILE を確認してください。" >&2
    exit 1
    ;;
  --print-target)
    exec "$BINARY_FILE" "$AEROSPACE_BIN" --print-target
    ;;
  --print-frontmost-on-screen)
    [[ -n "${2:-}" ]] || exit 0
    exec "$BINARY_FILE" "$AEROSPACE_BIN" --print-frontmost-on-screen "$2"
    ;;
  --raise-window)
    [[ -n "${2:-}" ]] || exit 0
    exec "$BINARY_FILE" "$AEROSPACE_BIN" --raise-window "$2"
    ;;
esac

exec "$BINARY_FILE" "$AEROSPACE_BIN" --lock-file "$LOCK_FILE" >>"$LOG_FILE" 2>&1
