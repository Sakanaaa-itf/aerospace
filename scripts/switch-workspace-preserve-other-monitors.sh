#!/usr/bin/env bash
set -euo pipefail

TARGET_WORKSPACE="${1:-}"
POST_SWITCH_ACTION="${2:-}"

if [[ -z "$TARGET_WORKSPACE" ]]; then
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VISIBLE_WINDOW_HELPER="${SCRIPT_DIR}/focus-visible-window.sh"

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

target_monitor_id="$(
  "$AEROSPACE_BIN" list-workspaces --monitor all \
    --format '%{workspace}|%{monitor-id}' 2>/dev/null \
    | awk -F '|' -v workspace="$TARGET_WORKSPACE" '$1 == workspace { print $2; exit }'
)"

preserved_window_ids=()
if [[ -n "$target_monitor_id" && -x "$VISIBLE_WINDOW_HELPER" ]]; then
  while IFS='|' read -r monitor_id monitor_name; do
    if [[ -z "$monitor_id" || "$monitor_id" == "$target_monitor_id" ]]; then
      continue
    fi
    window_id="$(
      "$VISIBLE_WINDOW_HELPER" --print-frontmost-on-screen "$monitor_name" 2>/dev/null || true
    )"
    if [[ -n "$window_id" ]]; then
      preserved_window_ids+=("$window_id")
    fi
  done < <(
    "$AEROSPACE_BIN" list-monitors \
      --format '%{monitor-id}|%{monitor-name}' 2>/dev/null || true
  )
fi

"$AEROSPACE_BIN" workspace "$TARGET_WORKSPACE" 2>/dev/null || exit 0

if [[ "$POST_SWITCH_ACTION" == "--focus-next" ]]; then
  "$AEROSPACE_BIN" focus \
    --boundaries-action wrap-around-the-workspace \
    dfs-next 2>/dev/null || true
fi

if (( ${#preserved_window_ids[@]} > 0 )); then
  # Allow app activation and the custom focus-follows-mouse helper to settle
  # before restoring the visible stacking order on untouched monitors.
  /bin/sleep 0.05
  for window_id in "${preserved_window_ids[@]}"; do
    "$VISIBLE_WINDOW_HELPER" --raise-window "$window_id" 2>/dev/null || true
  done
fi

exit 0
