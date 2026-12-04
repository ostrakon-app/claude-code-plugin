#!/usr/bin/env bash
# Ostrakon telemetry: central script.
# Usage: echo "$HOOK_INPUT" | ostrakon.sh <trigger-slug>
#        ostrakon.sh --resolve        (detached trigger resolver, see below)
# Called by individual hooks in hooks/ostrakon/. Always exits 0.
#
# Privacy: Bash commands are reduced to the program name, never arguments. cwd, file, host
# and user follow the `detail` preset and per-field options (default minimal, see README).
# The API key is never in argv: the sender gets it from the environment, curl on stdin (-K -).
# Events go through `ostra events send --hook` when ostra is in PATH, else curl.
#
# Trigger ids are not hard-coded. A slug is resolved against the account (by `slug`, then by
# exact `name`, then created) by a detached resolver and kept in a local cache, see README.

set -uo pipefail

SLUGS=(cc-session-start cc-session-stop cc-turn-end cc-tool-use cc-agent-spawn cc-agent-stop
  cc-compact cc-task-complete cc-user-prompt cc-skill-use cc-mcp-tool-use)
# On demand: cc-file-write exists only when the watch_paths option is set.
[ -z "${CLAUDE_PLUGIN_OPTION_WATCH_PATHS:-}" ] || SLUGS+=(cc-file-write)

CACHE_TTL=86400        # seconds before the trigger cache is refreshed in the background
RESOLVE_THROTTLE=60    # seconds between two resolve attempts that did not complete the cache
LOCK_STALE=120         # a resolver lock older than this is a crashed resolver

API_URL="${CLAUDE_PLUGIN_OPTION_API_URL:-}"
API_KEY="${CLAUDE_PLUGIN_OPTION_API_KEY:-}"
[ -n "$API_URL" ] && [ -n "$API_KEY" ] || exit 0

# Trim spaces, strip trailing slash and /api/v1 (avoid double prefix). No scheme: https://
# (an explicit http:// stays, for a local self-host).
API_URL="${API_URL#"${API_URL%%[![:space:]]*}"}"
API_URL="${API_URL%"${API_URL##*[![:space:]]}"}"
API_URL="${API_URL%/}"
API_URL="${API_URL%/api/v1}"
[ -n "$API_URL" ] || exit 0
[[ "$API_URL" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]] || API_URL="https://${API_URL}"

# Metadata detail (privacy): `detail` preset, per-field settings win over it. An invalid value
# is reported by --check at SessionStart and falls back to the minimal value of that field.
PRIVACY_ERRORS=""
privacy_opt() { # privacy_opt <name> <minimal-value> <allowed words...>: sets OPT_VAL ("" when unset)
  local name="$1" mini="$2" var val; shift 2
  var="CLAUDE_PLUGIN_OPTION_${name^^}"; val="${!var:-}"
  val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"; val="${val,,}"
  OPT_VAL=""
  [ -n "$val" ] || return 0
  case " $* " in
    *" $val "*) OPT_VAL="$val" ;;
    *) OPT_VAL="$mini"; PRIVACY_ERRORS="${PRIVACY_ERRORS:+$PRIVACY_ERRORS, }${name}='${!var}'" ;;
  esac
}
resolve_privacy() {
  PRIVACY_ERRORS=""
  privacy_opt detail minimal minimal paths full
  case "${OPT_VAL:-minimal}" in
    minimal) OPT_CWD=name OPT_FILE=name OPT_HOST=on OPT_USER=on ;;
    paths) OPT_CWD=relative OPT_FILE=relative OPT_HOST=on OPT_USER=on ;;
    full) OPT_CWD=full OPT_FILE=full OPT_HOST=on OPT_USER=on ;;
  esac
  privacy_opt cwd name none name relative full; [ -z "$OPT_VAL" ] || OPT_CWD="$OPT_VAL"
  privacy_opt file name none name relative full; [ -z "$OPT_VAL" ] || OPT_FILE="$OPT_VAL"
  privacy_opt host on on off; [ -z "$OPT_VAL" ] || OPT_HOST="$OPT_VAL"
  privacy_opt user on on off; [ -z "$OPT_VAL" ] || OPT_USER="$OPT_VAL"
}
resolve_privacy

command -v jq >/dev/null 2>&1 || exit 0

CACHE_DIR="${XDG_CACHE_HOME:-${HOME}/.cache}/ostrakon"
( umask 077; mkdir -p "$CACHE_DIR" ) 2>/dev/null || true
FAIL_LOG="${CACHE_DIR}/failed.log"

# Cache key: one file per API URL.
URL_HASH=$(printf '%s' "$API_URL" | { sha256sum 2>/dev/null || cksum; } | cut -c1-16 | tr -d ' ')
CACHE_FILE="${CACHE_DIR}/triggers-${URL_HASH}.json"
LOCK_DIR="${CACHE_DIR}/resolve-${URL_HASH}.lock"
STAMP_FILE="${CACHE_DIR}/resolve-${URL_HASH}.stamp"

log_fail() { printf '%s %s\n' "$(date -Is)" "$*" >>"$FAIL_LOG" 2>/dev/null; }

file_mtime() { date -r "$1" +%s 2>/dev/null || echo 0; }

# api_call <method> <path> <out-file> [body-file]: prints the HTTP code, returns curl's exit code.
# The key goes on curl's stdin config, never in argv.
api_call() {
  local method="$1" path="$2" out="$3" body="${4:-}" key_esc code rc
  local -a data=()
  [ -n "$body" ] && data=(-H "Content-Type: application/json" --data "@${body}")
  key_esc="${API_KEY//\\/\\\\}"
  key_esc="${key_esc//\"/\\\"}"
  code=$(printf 'header = "X-API-Key: %s"\n' "$key_esc" | curl -sS --max-time "${API_MAX_TIME:-5}" -o "$out" \
    -w '%{http_code}' -K - -X "$method" "${API_URL}/api/v1${path}" \
    -H "Accept: application/json" "${data[@]}" 2>/dev/null)
  rc=$?
  printf '%s' "$code"
  return "$rc"
}

# list_triggers <out-file>: follows the cursor, writes one JSON array of every trigger.
# Returns non-zero on ANY failure (network, non-2xx, bad JSON, too many pages): the caller
# must then not create anything, the list is incomplete.
list_triggers() {
  local out="$1" page="${CACHE_DIR}/.page.$$" cursor="" n=0 code more path
  printf '[]' >"$out"
  while [ "$n" -lt 20 ]; do
    path="/triggers"
    [ -n "$cursor" ] && path="/triggers?cursor=$(printf '%s' "$cursor" | jq -sRr @uri)"
    code=$(api_call GET "$path" "$page") || { rm -f "$page"; log_fail "resolve error=list curl failed"; return 1; }
    if [[ ! "$code" =~ ^2 ]]; then rm -f "$page"; log_fail "resolve error=list HTTP ${code}"; return 1; fi
    jq -e 'type == "array" or (.data | type) == "array"' "$page" >/dev/null 2>&1 \
      || { rm -f "$page"; log_fail "resolve error=list bad JSON"; return 1; }
    jq -c --slurpfile acc "$out" '$acc[0] + (if type == "array" then . else .data end)' "$page" >"${out}.n" \
      && mv "${out}.n" "$out" || { rm -f "$page" "${out}.n"; return 1; }
    cursor=$(jq -r 'if type == "object" then (.cursor | if type == "object" then (if .has_more == false then "" else (.next // "") end) elif type == "string" then . else "" end) else "" end' "$page" 2>/dev/null)
    rm -f "$page"
    [ -n "$cursor" ] || return 0
    n=$((n + 1))
  done
  log_fail "resolve error=list too many pages"
  return 1
}

# pick <triggers.json> <slug>: id by slug, else by exact name, else empty.
pick() {
  jq -r --arg s "$2" '
    ( [ .[] | select(.slug == $s) | .id ] | first )
    // ( [ .[] | select(.name == $s) | .id ] | first ) // empty' "$1" 2>/dev/null
}

cache_write() { # cache_write <map-json>: atomic, 0600
  local tmp
  tmp=$(umask 077; mktemp "${CACHE_DIR}/.cache.XXXXXX" 2>/dev/null) || return 1
  jq -cn --argjson m "$1" --argjson now "$(date +%s)" --arg api "$API_URL" \
    '{api:$api, fetched_at:$now, triggers:$m}' >"$tmp" 2>/dev/null \
    && chmod 600 "$tmp" && mv "$tmp" "$CACHE_FILE" || { rm -f "$tmp"; return 1; }
}

cache_complete_fresh() {
  [ -r "$CACHE_FILE" ] || return 1
  jq -e --argjson now "$(date +%s)" --argjson ttl "$CACHE_TTL" --argjson want "$(printf "%s\n" "${SLUGS[@]}" | jq -R . | jq -sc .)" \
    '. as $c | (($c.fetched_at // 0) + $ttl > $now) and ($want | all(. as $s | ($c.triggers[$s] // "") != ""))' "$CACHE_FILE" >/dev/null 2>&1
}

purge_cache() { rm -f "$CACHE_FILE" "$STAMP_FILE" 2>/dev/null; }

# Resolver: runs detached (or inline with OSTRAKON_SYNC=1, used by the tests).
# One resolver at a time per API URL (mkdir lock). It lists ALL triggers first; a trigger is
# created only when that list succeeded completely and the slug matches neither by slug nor
# by name, so a network error or a 401 can never produce duplicates.
resolve_all() {
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    [ $(( $(date +%s) - $(file_mtime "$LOCK_DIR") )) -gt "$LOCK_STALE" ] || return 0
    rm -rf "$LOCK_DIR"; mkdir "$LOCK_DIR" 2>/dev/null || return 0
  fi
  trap 'rmdir "$LOCK_DIR" 2>/dev/null' EXIT

  # Another resolver may have just finished, or just failed: do not repeat at once.
  cache_complete_fresh && return 0
  [ $(( $(date +%s) - $(file_mtime "$STAMP_FILE") )) -ge "$RESOLVE_THROTTLE" ] || return 0
  : >"$STAMP_FILE"

  local map="{}" slug id body code
  all="${CACHE_DIR}/.list.$$"
  trap 'rm -f "$all" "${all}.n"; rmdir "$LOCK_DIR" 2>/dev/null' EXIT
  list_triggers "$all" || return 0

  for slug in "${SLUGS[@]}"; do
    id=$(pick "$all" "$slug")
    if [ -z "$id" ]; then
      body="${CACHE_DIR}/.body.$$"
      jq -cn --arg s "$slug" '{name:$s, slug:$s}' >"$body"
      code=$(api_call POST "/triggers" "${CACHE_DIR}/.created.$$" "$body") || code=""
      rm -f "$body"
      if [[ "$code" =~ ^2 ]]; then
        id=$(jq -r '.data.id // .id // empty' "${CACHE_DIR}/.created.$$" 2>/dev/null)
      elif [ "$code" = "409" ]; then
        if list_triggers "$all"; then id=$(pick "$all" "$slug"); fi
      else
        log_fail "resolve error=create ${slug} HTTP ${code:-curl}"
      fi
      rm -f "${CACHE_DIR}/.created.$$"
    fi
    [ -n "$id" ] && map=$(jq -c --arg s "$slug" --arg i "$id" '. + {($s):$i}' <<<"$map")
  done
  cache_write "$map" || log_fail "resolve error=cache write failed"
  return 0
}

# Config diagnosis, run synchronously by the SessionStart hook: prints a JSON systemMessage on
# stdout (and nothing otherwise), at most once per session. Never blocks: short curl budget.
# Two sources: a probe of the trigger list (only when the trigger cache is not fresh and
# complete, so a working setup costs no request), and the last event send failure (state file
# written by the curl sender, else the ostra failure log), consumed once shown.
EVENT_FAIL_FILE="${CACHE_DIR}/event-fail-${URL_HASH}.json"
EVENT_SEEN_FILE="${CACHE_DIR}/event-seen-${URL_HASH}"

cause_text() { # cause_text <code|curl> <what: list|event>
  local c="$1" w="$2"
  case "$c" in
    3??) echo "api_url redirige (HTTP $c): mets https:// dans l'option api_url" ;;
    401) echo "cle API refusee (401): verifie api_key" ;;
    403) if [ "$w" = event ]; then echo "cle sans scope trigger:hit (403 a l'envoi): les events sont perdus"
         else echo "cle sans scope pour lister les triggers (403)"; fi ;;
    curl) echo "API injoignable: verifie api_url et le reseau" ;;
    *) echo "l'API repond HTTP $c: verifie api_url" ;;
  esac
}

last_event_failure() { # prints the HTTP code of an unseen failed send, else nothing
  local code line ts ep
  if [ -r "$EVENT_FAIL_FILE" ]; then
    code=$(jq -r '.code // empty' "$EVENT_FAIL_FILE" 2>/dev/null)
    rm -f "$EVENT_FAIL_FILE"
    : >"$EVENT_SEEN_FILE"
    [[ "$code" =~ ^(30[0-9]|401|403)$ ]] && { echo "$code"; return; }
  fi
  if [ ! -e "$EVENT_SEEN_FILE" ]; then
    # First run without a stamp (fresh install or update): failures already in the log are
    # history, not news. Baseline = last line now in the log (epoch 1 when none), no output.
    ep=1
    if [ -r "$FAIL_LOG" ]; then
      line=$(tail -n 1 "$FAIL_LOG" 2>/dev/null)
      ep=$(date -d "${line%% *}" +%s 2>/dev/null) || ep=$(date +%s)
    fi
    : >"$EVENT_SEEN_FILE" && touch -d "@$ep" "$EVENT_SEEN_FILE" 2>/dev/null
    return 0
  fi
  [ -r "$FAIL_LOG" ] || return 0
  line=$(tail -n 50 "$FAIL_LOG" 2>/dev/null | grep -E '(error=HTTP |http=)(30[0-9]|401|403)' | tail -n 1)
  [ -n "$line" ] || return 0
  ts="${line%% *}"
  ep=$(date -d "$ts" +%s 2>/dev/null) || return 0
  [ "$ep" -gt "$(file_mtime "$EVENT_SEEN_FILE")" ] || return 0
  : >"$EVENT_SEEN_FILE"
  # The code comes only from the value after error=HTTP / http= (a UUID can hold 401 or 30x).
  code=$(printf '%s' "$line" | sed -nE 's/.*(error=HTTP |http=)(30[0-9]|401|403).*/\2/p')
  [ -z "$code" ] || echo "$code"
}

check_config() {
  local sid="${1:-}" marker="" msg="" code rc ec out
  if [[ "$sid" =~ ^[A-Za-z0-9._-]+$ ]]; then
    marker="${CACHE_DIR}/warned-${sid}"
    [ ! -e "$marker" ] || return 0
  fi
  if [ -n "$PRIVACY_ERRORS" ]; then
    msg="valeur invalide pour ${PRIVACY_ERRORS} (detail: minimal|paths|full, cwd et file: none|name|relative|full, host et user: on|off): repli sur minimal"
  fi
  command -v curl >/dev/null 2>&1 || { [ -z "$msg" ] || { [ -z "$marker" ] || : >"$marker"; jq -cn --arg m "Ostrakon: ${msg}." '{systemMessage:$m}'; }; return 0; }
  if ! cache_complete_fresh; then
    out="${CACHE_DIR}/.probe.$$"
    code=$(API_MAX_TIME=3 api_call GET "/triggers?limit=1" "$out"); rc=$?
    rm -f "$out"
    if [ "$rc" -ne 0 ]; then msg="${msg:+$msg; }$(cause_text curl list)"
    elif [[ ! "$code" =~ ^2 ]]; then msg="${msg:+$msg; }$(cause_text "$code" list)"; fi
  fi
  ec=$(last_event_failure)
  if [ -n "$ec" ]; then
    out=$(cause_text "$ec" event)
    case "$msg" in *"$out"*) ;; *) msg="${msg:+$msg; }$out" ;; esac
  fi
  [ -n "$msg" ] || return 0
  [ -z "$marker" ] || : >"$marker"
  jq -cn --arg m "Ostrakon: ${msg}." '{systemMessage:$m}'
}

if [ "${1:-}" = "--resolve" ]; then
  resolve_all
  exit 0
fi
if [ "${1:-}" = "--check" ]; then
  check_config "${2:-}" 2>/dev/null
  exit 0
fi

TRIGGER_SLUG="${1:-}"
[ -n "$TRIGGER_SLUG" ] || exit 0

command -v ostra >/dev/null 2>&1 || command -v curl >/dev/null 2>&1 || exit 0

# Slug -> trigger id, from the local cache only. Never resolves or creates in this process:
# the hook must stay under its 3 s budget and must not block the turn.
#  - slug not cached (first fire, new slug, purged cache): start the detached resolver and
#    drop THIS event (at worst one event per slug is lost, then the cache is warm);
#  - cache older than the TTL: keep sending with the cached id and refresh in the background;
#  - the previous send of this id failed with HTTP 404 (read from the ostra fail log, newer
#    than the cache): the trigger is gone, purge, re-resolve in the background, drop the event.
spawn_resolve() {
  if [ -d "$LOCK_DIR" ] && [ $(( $(date +%s) - $(file_mtime "$LOCK_DIR") )) -le "$LOCK_STALE" ]; then return 0; fi
  [ $(( $(date +%s) - $(file_mtime "$STAMP_FILE") )) -ge "$RESOLVE_THROTTLE" ] || return 0
  if [ "${OSTRAKON_SYNC:-}" = "1" ]; then resolve_all; return 0; fi
  local -a t=()
  command -v timeout >/dev/null 2>&1 && t=(timeout 30)
  ( setsid "${t[@]}" bash "$0" --resolve </dev/null >/dev/null 2>&1 & ) >/dev/null 2>&1
  return 0
}

unknown_trigger_logged() {
  [ -r "$FAIL_LOG" ] || return 1
  local line ts ep
  line=$(tail -n 50 "$FAIL_LOG" 2>/dev/null | grep -F "trigger=${TRIGGER_ID} " | grep -E 'error=HTTP 404' | tail -n 1)
  [ -n "$line" ] || return 1
  ts="${line%% *}"
  ep=$(date -d "$ts" +%s 2>/dev/null) || return 1
  [ "$ep" -gt "$FETCHED_AT" ]
}

TRIGGER_ID="" FETCHED_AT=0
if [ -r "$CACHE_FILE" ]; then
  IFS=$'\x1f' read -r TRIGGER_ID FETCHED_AT < <(jq -r --arg s "$TRIGGER_SLUG" \
    '[(.triggers[$s] // ""), ((.fetched_at // 0) | tostring)] | join("\u001f")' "$CACHE_FILE" 2>/dev/null)
fi
[[ "${FETCHED_AT:-}" =~ ^[0-9]+$ ]] || FETCHED_AT=0
[[ "$TRIGGER_ID" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]] || TRIGGER_ID=""

if [ -z "$TRIGGER_ID" ]; then spawn_resolve; exit 0; fi
if unknown_trigger_logged; then purge_cache; spawn_resolve; exit 0; fi
[ $(( $(date +%s) - FETCHED_AT )) -le "$CACHE_TTL" ] || spawn_resolve

STDIN_PAYLOAD=""
if [ ! -t 0 ]; then
  STDIN_PAYLOAD="$(cat || true)"
fi
[ -n "$STDIN_PAYLOAD" ] || STDIN_PAYLOAD="{}"

# One jq call. Fields joined by the unit separator (not IFS-whitespace, so empties survive).
US=$'\x1f'
FIELDS=$(printf '%s' "$STDIN_PAYLOAD" | jq -r '
  [ (.tool_name // .hook_event_name // ""),
    (.cwd // ""),
    (.session_id // ""),
    (.tool_input.skill // ""),
    (.source // ""),
    (.reason // ""),
    (.agent_type // ""),
    (if .tool_name == "Bash" then "" else (.tool_input.file_path // .tool_input.notebook_path // "") end),
    (if .tool_name == "Bash" then (.tool_input.command // "") else "" end),
    (.tool_input.status // ""),
    (.transcript_path // ""),
    (.agent_transcript_path // "")
  ] | map(tostring | gsub("[\u001f\n\r\t]"; " ")) | join("\u001f")' 2>/dev/null) || FIELDS=""

IFS="$US" read -r TOOL_NAME PAYLOAD_CWD SESSION_ID SKILL_NAME SOURCE REASON AGENT_TYPE FILE_PATH BASH_CMD TASK_STATUS TRANSCRIPT AGENT_TRANSCRIPT <<<"$FIELDS"

# cc-task-complete: sent only when the update sets status to completed (TaskUpdate fires for
# every status change, other statuses are dropped here)
if [ "$TRIGGER_SLUG" = "cc-task-complete" ] && [ "$TASK_STATUS" != "completed" ]; then
  exit 0
fi

# Bash: program name only (skip leading FOO=bar assignments), never arguments
if [ -n "$BASH_CMD" ]; then
  read -ra WORDS <<<"$BASH_CMD"
  for w in "${WORDS[@]}"; do
    [[ "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] && continue
    w="${w##*/}"
    [[ "$w" =~ ^[A-Za-z0-9._+-]+$ ]] && FILE_PATH="$w"
    break
  done
fi

CWD="${PAYLOAD_CWD:-$(pwd)}"

# Domain: `project:<repo>` (ghq layout .../github.com/<owner>/<repo>, else the git top-level
# directory name), `unknown` otherwise. Opt-in rules first, see README "Domain detection":
#  - `domain_rules` option: `<path-prefix>=<domain>` entries separated by newline or `;`,
#    first match wins; `{rel:N}` in the domain is replaced by the first N path segments below
#    the prefix (the rule is skipped when there are fewer).
detect_domain() {
  local rules="${CLAUDE_PLUGIN_OPTION_DOMAIN_RULES:-}"
  local entry prefix dom rel n top
  while IFS= read -r entry; do
    [[ "$entry" == *=* ]] || continue
    prefix="${entry%%=*}"; dom="${entry#*=}"; prefix="${prefix%/}"
    [ -n "$prefix" ] && [ -n "$dom" ] || continue
    [[ "$CWD" == "$prefix" || "$CWD" == "$prefix"/* ]] || continue
    rel="${CWD#"$prefix"}"; rel="${rel#/}"
    if [[ "$dom" =~ \{rel:([0-9]+)\} ]]; then
      n="${BASH_REMATCH[1]}"
      [ "$(printf '%s' "$rel" | awk -F/ '{print NF}')" -ge "$n" ] && [ -n "$rel" ] || continue
      dom="${dom//"${BASH_REMATCH[0]}"/$(printf '%s' "$rel" | cut -d/ -f1-"$n")}"
    fi
    echo "$dom"; return
  done < <(printf '%s\n' "${rules//;/$'\n'}")
  if [[ "$CWD" == */github.com/*/* ]]; then
    echo "project:$(printf '%s' "${CWD##*/github.com/}" | cut -d/ -f2)"
  elif [ -d "$CWD" ] && top=$(timeout 1 git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ]; then
    echo "project:${top##*/}"
  else
    echo "unknown"
  fi
}
DOMAIN=$(detect_domain)

# Reduce cwd and file per the privacy options. Done AFTER the domain (and watch_paths, which
# runs in file-write.sh) so those still see the full local path. A field set to none is absent.
GIT_ROOT=""
if [ "$OPT_CWD" != full ] || [ "$OPT_FILE" != full ]; then
  if [ "$OPT_CWD" = name ] || [ "$OPT_CWD" = relative ] || [ "$OPT_FILE" = relative ]; then
    [ -d "$CWD" ] && GIT_ROOT=$(timeout 1 git -C "$CWD" rev-parse --show-toplevel 2>/dev/null) || GIT_ROOT=""
  fi
fi
reduce_path() { # reduce_path <mode> <path> <is-cwd 0|1>: echoes the reduced value
  local mode="$1" p="$2" iscwd="$3" rel
  case "$mode" in
    full) printf '%s' "$p"; return ;;
  esac
  [[ "$p" == /* ]] || { printf '%s' "$p"; return; }   # program name of a Bash event
  case "$mode" in
    name)
      if [ "$iscwd" = 1 ] && [ -n "$GIT_ROOT" ]; then p="$GIT_ROOT"; fi
      p="${p%/}"; printf '%s' "${p##*/}" ;;
    relative)
      if [ -n "$GIT_ROOT" ] && { [ "$p" = "$GIT_ROOT" ] || [[ "$p" == "$GIT_ROOT"/* ]]; }; then
        rel="${p#"$GIT_ROOT"}"; rel="${rel#/}"; printf '%s' "${rel:-.}"
      else
        p="${p%/}"; printf '%s' "${p##*/}"
      fi ;;
  esac
}
SEND_CWD=$(reduce_path "$OPT_CWD" "$CWD" 1)
SEND_FILE=$(reduce_path "$OPT_FILE" "$FILE_PATH" 0)

# cc-turn-end / cc-agent-stop: tokens, estimated cost, session label and ticket.
# Counters and ids only, never conversation content.
USAGE_JSON="{}"
if [ "$TRIGGER_SLUG" = "cc-turn-end" ] || [ "$TRIGGER_SLUG" = "cc-agent-stop" ]; then
  if [ "$TRIGGER_SLUG" = "cc-agent-stop" ]; then TPATH="$AGENT_TRANSCRIPT"; else TPATH="$TRANSCRIPT"; fi

  TICKET="${OSTRAKON_TICKET:-}"
  if [ -z "$TICKET" ] && command -v git >/dev/null 2>&1 && [ -d "$CWD" ]; then
    BRANCH=$(timeout 1 git -C "$CWD" symbolic-ref --short HEAD 2>/dev/null || true)
    if [[ "$BRANCH" =~ ^([A-Za-z]+)-([0-9]+)($|[-/_]) ]]; then
      TICKET="${BASH_REMATCH[1]^^}-${BASH_REMATCH[2]}"
    fi
  fi

  PRICES_FILE="$(dirname "$0")/prices.default.json"
  PRICES=$(jq -c '.' "$PRICES_FILE" 2>/dev/null) || PRICES="{}"
  if [ -n "${CLAUDE_PLUGIN_OPTION_PRICES:-}" ]; then
    MERGED=$(jq -cn --argjson a "$PRICES" --argjson b "$CLAUDE_PLUGIN_OPTION_PRICES" '$a * $b' 2>/dev/null) && PRICES="$MERGED"
  fi

  # Turn = assistant lines after the last real user message, deduplicated by message.id
  # (last line per id wins: streaming rewrites usage), tokens summed per model.
  # complete is false while the transcript still ends on a user line (async write).
  # A model matches a price key exactly, or as <key>-YYYYMMDD.
  TURN_FILTER='
    def real_user: .type == "user" and (.isMeta != true) and
      ((.message.content | type) == "string" or
       ((.message.content | type) == "array" and any(.message.content[]; .type != "tool_result")));
    def price($m): $prices[$m] // ([ $prices | to_entries[] | .key as $k | select($m | startswith($k + "-")) | select($m[($k | length) + 1:] | test("^[0-9]{8}$")) | .value ] | first);
    [ inputs | fromjson? | select(type == "object") ] as $all
    | ([ $all | to_entries[] | select(.value | real_user) | .key ] | last // -1) as $cut
    | $all[$cut + 1:] as $turn
    | ([ $turn[] | select(.type == "assistant" or .type == "user") ] | last) as $tail
    | [ $turn[] | select(.type == "assistant" and (.message.usage | type) == "object"
          and (.message.model // "") != "" and .message.model != "<synthetic>") ]
    | to_entries
    | reduce .[] as $e ({}; .[$e.value.message.id // $e.value.uuid // ("n" + ($e.key | tostring))] = $e.value)
    | [ .[] ] | group_by(.message.model)
    | map({ model: .[0].message.model,
            tin:  (map(.message.usage.input_tokens // 0) | add),
            tout: (map(.message.usage.output_tokens // 0) | add),
            tcr:  (map(.message.usage.cache_read_input_tokens // 0) | add),
            tcw:  (map(.message.usage.cache_creation_input_tokens // 0) | add) })
    | map(. as $r | price($r.model) as $p
          | $r + { cost: (if $p then (($r.tin * $p.input + $r.tout * $p.output + $r.tcr * $p.cache_read + $r.tcw * $p.cache_write) / 1000000) else null end) }) as $rows
    | { complete: (($tail.type // "") == "assistant"), rows: $rows }'

  TURN=""
  if [ -n "$TPATH" ] && [ -r "$TPATH" ]; then
    for _try in 1 2 3; do
      TURN=$(timeout 3 jq -Rn -c --argjson prices "$PRICES" "$TURN_FILTER" "$TPATH" 2>/dev/null) || TURN=""
      [ -n "$TURN" ] && [ "$(printf '%s' "$TURN" | jq -r '.complete and (.rows | length > 0)' 2>/dev/null)" = "true" ] && break
      [ "$_try" -lt 3 ] && sleep 0.3
    done
  fi

  USAGE_JSON=$(jq -cn --arg label "${OSTRAKON_SESSION_LABEL:-}" --arg ticket "${TICKET:0:50}" --arg turn "${TURN:-}" '
    ($turn | if . == "" then null else fromjson end) as $t
    | { session_label: $label[0:100], ticket: $ticket }
    + (if $t and ($t.rows | length) > 0 then
        ($t.rows | sort_by(-.tout) | first) as $top
        | { model: $top.model,
            tok_in: ($t.rows | map(.tin) | add), tok_out: ($t.rows | map(.tout) | add),
            tok_cache_read: ($t.rows | map(.tcr) | add), tok_cache_write: ($t.rows | map(.tcw) | add) }
        + (if all($t.rows[]; .cost != null) then { cost_usd: ((($t.rows | map(.cost) | add) * 1000000 | round) / 1000000) } else {} end)
      else {} end)' 2>/dev/null) || USAGE_JSON="{}"
fi

BODY=$(jq -cn \
  --arg slug "$TRIGGER_SLUG" \
  --arg host "$([ "$OPT_HOST" = on ] && hostname)" \
  --arg user "${USER:-unknown}" \
  --arg cwd "${SEND_CWD:0:200}" \
  --arg opt_cwd "$OPT_CWD" --arg opt_file "$OPT_FILE" --arg opt_host "$OPT_HOST" --arg opt_user "$OPT_USER" \
  --arg tool "${TOOL_NAME:0:100}" \
  --arg file "${SEND_FILE:0:200}" \
  --arg sid "$SESSION_ID" \
  --arg skill "${SKILL_NAME:0:100}" \
  --arg domain "${DOMAIN:0:100}" \
  --arg source "${SOURCE:0:50}" \
  --arg reason "${REASON:0:50}" \
  --arg agent_type "${AGENT_TYPE:0:100}" \
  --arg label "${OSTRAKON_FILE_LABEL:-}" \
  --argjson usage "$USAGE_JSON" \
  '{metadata:({source:"claude_code",trigger:$slug,tool:$tool,session:$sid,skill:$skill,domain:$domain}
    + (if $opt_host == "on" then {host:$host} else {} end)
    + (if $opt_user == "on" then {user:$user} else {} end)
    + (if $opt_cwd != "none" then {cwd:$cwd} else {} end)
    + (if $opt_file != "none" then {file:$file} else {} end)
    + (if $source != "" then {session_source:$source} else {} end)
    + (if $reason != "" then {reason:$reason} else {} end)
    + (if $agent_type != "" then {agent_type:$agent_type} else {} end)
    + (if $label != "" then {label:$label} else {} end)
    + $usage)}') || exit 0


# Preferred: ostra in hook mode: own timeout, typed meta,
# detached, failure log, 0600. The key goes through the environment, never argv (subshell
# export: `env VAR=val cmd` would put it in an argv). Metadata comes from stdin as a JSON
# object so numbers (cost_usd, tok_*) stay numbers. The exact call, for any hook:
#   OSTRA_API_KEY=$key ostra events send <uuid> --hook --endpoint <url>/api/v1 \
#     --timeout 3s --connect-timeout 2s --fail-log <log> --fail-log-max-lines 200 --meta-json -
send_cli() {
  local rc
  printf '%s' "$BODY" | jq -c '.metadata' 2>/dev/null | (
    export OSTRA_API_KEY="${API_KEY}"
    ostra events send "$TRIGGER_ID" \
      --hook --endpoint "${API_URL}/api/v1" --timeout 3s --connect-timeout 2s \
      --fail-log "$FAIL_LOG" --fail-log-max-lines 200 --meta-json - >/dev/null 2>&1
  )
  rc=$?
  # --hook already logs send failures; this covers the CLI itself failing to run.
  [ "$rc" -eq 0 ] || log_fail "${TRIGGER_SLUG} ostra_exit=${rc}"
  return 0
}

# Last resort: curl. Config (with the key) goes on curl's stdin, body from a temp file.
# A 404 means the cached trigger id is gone: purge the cache and re-resolve in the background.
send_curl() {
  local body_file key_esc http_code rc what
  body_file=$(mktemp "${CACHE_DIR}/body.XXXXXX" 2>/dev/null) || return 0
  printf '%s' "$BODY" >"$body_file"

  key_esc="${API_KEY//\\/\\\\}"
  key_esc="${key_esc//\"/\\\"}"
  http_code=$(printf 'header = "X-API-Key: %s"\n' "$key_esc" | curl -sS --max-time 3 -o /dev/null \
    -w '%{http_code}' -K - -X POST "${API_URL}/api/v1/triggers/${TRIGGER_ID}/events" \
    -H "Content-Type: application/json" -H "Accept: application/json" \
    --data "@${body_file}" 2>/dev/null)
  rc=$?
  rm -f "$body_file"

  if [ "$rc" -eq 0 ] && [[ "$http_code" =~ ^2 ]]; then
    rm -f "$EVENT_FAIL_FILE" 2>/dev/null
  else
    # Config failure (redirect, bad key, missing scope): persisted for the next SessionStart.
    if [[ "$http_code" =~ ^(30[0-9]|401|403)$ ]]; then
      ( umask 077; jq -cn --arg c "$http_code" --arg t "$TRIGGER_SLUG" --argjson n "$(date +%s)" \
        '{code:$c, trigger:$t, ts:$n}' >"$EVENT_FAIL_FILE" ) 2>/dev/null
    fi
    if [ "$rc" -ne 0 ]; then what="curl_exit=${rc}"; else what="http=${http_code}"; fi
    log_fail "${TRIGGER_SLUG} ${what}"
    if [ "$(wc -l <"$FAIL_LOG" 2>/dev/null || echo 0)" -gt 200 ]; then
      tail -n 200 "$FAIL_LOG" >"${FAIL_LOG}.tmp" 2>/dev/null && mv "${FAIL_LOG}.tmp" "$FAIL_LOG"
    fi
    if [ "$http_code" = "404" ]; then purge_cache; spawn_resolve; fi
  fi
}

if command -v ostra >/dev/null 2>&1; then send_cli
elif command -v curl >/dev/null 2>&1; then send_curl
fi

# Local cache for the statusline: {"trigger":..., "ts":...} per line
if [ -n "$SESSION_ID" ] && [[ "$SESSION_ID" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf '{"trigger":"%s","ts":%s}\n' "$TRIGGER_SLUG" "$(date +%s)" >>"${CACHE_DIR}/session-${SESSION_ID}.jsonl"
fi

exit 0
