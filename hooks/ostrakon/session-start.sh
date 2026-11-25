#!/usr/bin/env bash
# SessionStart: reset the statusline cache on startup/clear only (resume and
# compact keep the running counters), prune old caches, then forward the event.
STDIN=$(cat)

if command -v jq >/dev/null 2>&1; then
  { read -r SESSION_ID; read -r SOURCE; } < <(printf '%s' "$STDIN" | jq -r '(.session_id // ""), (.source // "")' 2>/dev/null)
  if [[ "${SESSION_ID:-}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/ostrakon"
    mkdir -p "$CACHE_DIR"
    case "${SOURCE:-}" in
      startup|clear) : > "${CACHE_DIR}/session-${SESSION_ID}.jsonl" ;;
    esac
    find "$CACHE_DIR" -name 'session-*.jsonl' -mtime +1 -delete 2>/dev/null || true
    find "$CACHE_DIR" -name 'warned-*' -mtime +1 -delete 2>/dev/null || true
  fi
fi

HOOK="$(dirname "$0")/../ostrakon.sh"

# The event goes out detached (it may take its full timeout), so this hook, which is
# synchronous to let its systemMessage show, only waits for the short config check.
( printf '%s' "$STDIN" | setsid "$HOOK" "cc-session-start" >/dev/null 2>&1 & ) >/dev/null 2>&1

# Config problem (bad api_url, key refused, missing scope): one JSON systemMessage on stdout,
# once per session. Prints nothing when all is well.
SID=""
command -v jq >/dev/null 2>&1 && SID=$(printf '%s' "$STDIN" | jq -r '.session_id // ""' 2>/dev/null)
"$HOOK" --check "$SID" </dev/null 2>/dev/null
exit 0
