#!/usr/bin/env bash
# Tests for ostrakon.sh: turn/agent token + cost meta, trigger resolution and cache, senders,
# domain detection, watch_paths (file-write.sh), task completion. Usage: tests/run.sh
# Everything runs against stubs: a fake curl that acts as the API (never a real server), stub
# ostra CLI. Nothing here talks to the network or depends on any real account.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HOOK="$HERE/../hooks/ostrakon.sh"
FIX="$HERE/fixtures"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

SLUGS=(cc-session-start cc-session-stop cc-turn-end cc-tool-use cc-agent-spawn cc-agent-stop
  cc-compact cc-task-complete cc-user-prompt cc-skill-use cc-mcp-tool-use)
uid() { printf '00000000-0000-4000-8000-%012d' "$1"; }   # uid <index in SLUGS> (fake ids)
idx() { local i; for i in "${!SLUGS[@]}"; do [ "${SLUGS[$i]}" = "$1" ] && { echo "$i"; return; }; done; }

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/srv"
export SRV="$TMP/srv"

# Fake curl = fake API. State in $SRV: triggers.json (array), optional flags: neterr, list_code,
# paged, page2_code, post409, delay (seconds, on GET /triggers), event_code. Logs: calls.log
# ("METHOD path"), argv.log, creates.log (one slug per created trigger), stdin.log.
cat >"$TMP/bin/curl" <<'CURL'
#!/usr/bin/env bash
method=GET out=/dev/null data="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    -o) out="$2"; shift ;;
    --data) data="${2#@}"; shift ;;
    -w|-H|--max-time|-K) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$*" >>"$SRV/argv.log"
echo "$url" >>"$SRV/urls.log"
cat >>"$SRV/stdin.log"
path="${url#*/api/v1}"
echo "$method $path" >>"$SRV/calls.log"
[ -f "$SRV/neterr" ] && exit 7
reply() { printf '%s' "$2" >"$out"; printf '%s' "$1"; exit 0; }
case "$method $path" in
  "GET /triggers"*)
    [ -f "$SRV/delay" ] && sleep "$(cat "$SRV/delay")"
    if [ -f "$SRV/list_code" ]; then reply "$(cat "$SRV/list_code")" '{"error":"x"}'; fi
    if [ -f "$SRV/paged" ]; then
      if [[ "$path" == *cursor=c2* ]]; then
        [ -f "$SRV/page2_code" ] && reply "$(cat "$SRV/page2_code")" '{"error":"x"}'
        reply 200 "$(jq -c '{data: .[3:], cursor: {next: "", has_more: false}}' "$SRV/triggers.json")"
      fi
      reply 200 "$(jq -c '{data: .[:3], cursor: {next: "c2", has_more: true}}' "$SRV/triggers.json")"
    fi
    reply 200 "$(jq -c '{data: ., cursor: {next: "", has_more: false}}' "$SRV/triggers.json")" ;;
  "POST /triggers")
    slug=$(jq -r .slug "$data")
    n=$(jq -r 'length + 100' "$SRV/triggers.json")
    new=$(jq -cn --arg s "$slug" --argjson n "$n" '{id: ("00000000-0000-4000-8000-" + ("000000000000" + ($n|tostring))[-12:]), name: $s, slug: $s}')
    (flock 9; jq -c --argjson t "$new" '. + [$t]' "$SRV/triggers.json" >"$SRV/triggers.tmp" && mv "$SRV/triggers.tmp" "$SRV/triggers.json") 9>"$SRV/lock"
    if [ -f "$SRV/post409" ]; then reply 409 '{"error":"conflict"}'; fi
    echo "$slug" >>"$SRV/creates.log"
    reply 201 "$(jq -c '{data: .}' <<<"$new")" ;;
  "POST /triggers/"*"/events") [ -n "${CAPTURE:-}" ] && cp "$data" "$CAPTURE"; reply "$(cat "$SRV/event_code" 2>/dev/null || echo 200)" '{}' ;;
esac
reply 404 '{}'
CURL
chmod +x "$TMP/bin/curl"

# PATH without any real ostra, so the default run exercises the curl fallback
NOCLI_PATH=""
IFS=: read -ra _dirs <<<"$PATH"
for _d in "${_dirs[@]}"; do [ -x "$_d/ostra" ] || NOCLI_PATH="${NOCLI_PATH:+$NOCLI_PATH:}$_d"; done

FAIL=0
PASS=0
CACHE="$TMP/home/.cache/ostrakon"

URL_HASH=$(printf '%s' "http://x" | { sha256sum 2>/dev/null || cksum; } | cut -c1-16 | tr -d ' ')
CACHE_FILE="$CACHE/triggers-${URL_HASH}.json"

full_list() { # full_list [null-slug]: all 11 triggers; with an arg the slug field is null (name only)
  local i out="[]"
  for i in "${!SLUGS[@]}"; do
    out=$(jq -c --arg n "${SLUGS[$i]}" --arg id "$(uid "$i")" --arg ns "${1:-}" \
      '. + [{id:$id, name:$n, slug:(if $ns == "" then $n else null end)}]' <<<"$out")
  done
  echo "$out"
}
srv_reset() { rm -rf "$SRV"; mkdir -p "$SRV"; printf '%s' "${1:-[]}" >"$SRV/triggers.json"; rm -rf "$CACHE"; }
seed_cache() { # seed_cache [age-seconds]: fresh cache with the fake ids
  local i m="{}"
  mkdir -p "$CACHE"; chmod 700 "$CACHE"
  for i in "${!SLUGS[@]}"; do m=$(jq -c --arg s "${SLUGS[$i]}" --arg id "$(uid "$i")" '. + {($s):$id}' <<<"$m"); done
  jq -cn --argjson m "$m" --argjson t "$(( $(date +%s) - ${1:-0} ))" '{api:"http://x", fetched_at:$t, triggers:$m}' >"$CACHE_FILE"
  chmod 600 "$CACHE_FILE"
}

# run <trigger> <payload-json> [extra env as VAR=val ...]; leaves the body in $TMP/body.json
run() {
  local trigger="$1" payload="$2"; shift 2
  rm -f "$TMP/body.json"
  printf '%s' "$payload" | env -i PATH="$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" CAPTURE="$TMP/body.json" SRV="$SRV" \
    CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k "$@" \
    bash "$HOOK" "$trigger"
  RC=$?
}

check() { # check <name> <jq filter on body.metadata> (must output true)
  local name="$1" filter="$2"
  if [ "$RC" -eq 0 ] && [ "$(jq -r ".metadata | $filter" "$TMP/body.json" 2>/dev/null)" = "true" ]; then
    PASS=$((PASS + 1)); echo "ok   $name"
  else
    FAIL=$((FAIL + 1)); echo "FAIL $name (rc=$RC)"; jq -c .metadata "$TMP/body.json" 2>&1 | sed 's/^/     /'
  fi
}
assert() { # assert <name> <command...>
  local name="$1"; shift
  if "$@"; then PASS=$((PASS + 1)); echo "ok   $name"; else FAIL=$((FAIL + 1)); echo "FAIL $name"; fi
}
n_lines() { [ -f "$1" ] && wc -l <"$1" | tr -d ' ' || echo 0; }
cached_id() { jq -r --arg s "$1" '.triggers[$s] // ""' "$CACHE_FILE" 2>/dev/null; }

CWD_NOGIT="$TMP"
srv_reset; seed_cache

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/dup.jsonl\"}"
check "dedup by message.id, old turn ignored" \
  '.model == "claude-sonnet-5-5" and .tok_in == 30 and .tok_out == 100 and .tok_cache_read == 300 and .tok_cache_write == 50 and .cost_usd == 0.001215'
check "empty session_label and ticket" '.session_label == "" and .ticket == ""'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/multi.jsonl\"}" OSTRAKON_SESSION_LABEL=team-1 OSTRAKON_TICKET=CP-36
check "several models summed, dominant model, dated id priced" \
  '.model == "claude-opus-5-5" and .tok_in == 151 and .tok_out == 221 and .tok_cache_read == 1000 and .tok_cache_write == 500 and .cost_usd == 0.007139'
check "session_label and ticket from OSTRAKON_* env" '.session_label == "team-1" and .ticket == "CP-36"'

run cc-agent-stop "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/dup.jsonl\",\"agent_transcript_path\":\"$FIX/subagent.jsonl\",\"agent_type\":\"builder\"}"
check "subagent reads agent_transcript_path" \
  '.model == "claude-haiku-4-5" and .tok_in == 40 and .tok_out == 100 and .tok_cache_read == 600 and .cost_usd == 0.0006 and .agent_type == "builder"'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/unknown.jsonl\"}"
check "unknown model: tokens, no cost_usd" \
  '.model == "claude-future-9-9" and .tok_out == 20 and (has("cost_usd") | not)'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/unknown.jsonl\"}" \
  'CLAUDE_PLUGIN_OPTION_PRICES={"claude-future-9-9":{"input":1,"output":2,"cache_read":3,"cache_write":4}}'
check "prices option adds a model" '.cost_usd == 0.0003'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/dup.jsonl\"}" \
  'CLAUDE_PLUGIN_OPTION_PRICES={"claude-sonnet-5-5":{"input":0,"output":1,"cache_read":0,"cache_write":0}}'
check "prices option overrides a model" '.cost_usd == 0.0001'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/incomplete.jsonl\"}"
check "incomplete transcript: sends what is there" '.tok_out == 20'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$TMP/missing.jsonl\"}"
check "missing transcript: event still sent, no tokens" '.trigger == "cc-turn-end" and (has("tok_in") | not)'

run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/dup.jsonl\"}" CLAUDE_PLUGIN_OPTION_PRICES='not json'
check "invalid prices option: falls back to defaults" '.cost_usd == 0.001215'

# ticket from the git branch of cwd
git init -q -b cp-36 "$TMP/repo" 2>/dev/null
run cc-turn-end "{\"cwd\":\"$TMP/repo\",\"transcript_path\":\"$FIX/dup.jsonl\"}" GIT_CONFIG_GLOBAL=/dev/null
check "ticket from git branch" '.ticket == "CP-36"'

run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
check "other triggers carry no token meta" '(has("tok_in") | not) and (has("ticket") | not)'

# ---- senders: ostra, then curl ----
mkdir -p "$TMP/clibin"
for cli in ostra; do
  cat >"$TMP/clibin/$cli" <<'CLI'
#!/usr/bin/env bash
# Stub CLI: record who ran, argv (one per line), stdin and key-in-env, exit $CLI_RC.
echo "$(basename "$0")" >>"$CLI_WHO"
printf '%s\n' "$@" >"$CLI_ARGS"
cat >"$CLI_STDIN"
printf '%s' "${OSTRA_API_KEY:-}" >"$CLI_KEYENV"
exit "${CLI_RC:-0}"
CLI
  chmod +x "$TMP/clibin/$cli"
done
export_cli=(CLI_WHO="$TMP/cli.who" CLI_ARGS="$TMP/cli.args" CLI_STDIN="$TMP/cli.stdin" CLI_KEYENV="$TMP/cli.key")

cli_run() { # cli_run <trigger> <payload> [env...]; stub ostra first in PATH
  local trigger="$1" payload="$2" cdir="$TMP/clibin-ostra"; shift 2
  mkdir -p "$cdir"; cp "$TMP/clibin/ostra" "$cdir/ostra"
  rm -f "$TMP/body.json" "$TMP"/cli.* "$CACHE/failed.log"
  printf '%s' "$payload" | env -i PATH="$cdir:$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" CAPTURE="$TMP/body.json" SRV="$SRV" \
    "${export_cli[@]}" CLAUDE_PLUGIN_OPTION_API_URL=http://x/api/v1/ CLAUDE_PLUGIN_OPTION_API_KEY=sekrit-key "$@" \
    bash "$HOOK" "$trigger"
  RC=$?
}

srv_reset; seed_cache
cli_run cc-turn-end "{\"cwd\":\"$CWD_NOGIT\",\"transcript_path\":\"$FIX/dup.jsonl\"}"
assert "ostra present: ostra sends, curl not used" test "$RC" -eq 0 -a "$(cat "$TMP/cli.who")" = ostra -a ! -e "$TMP/body.json"
assert "ostra: events send <uuid> --hook, endpoint without double /api/v1" \
  test "$(sed -n '1,3p' "$TMP/cli.args" | paste -sd' ')" = "events send $(uid "$(idx cc-turn-end)")" \
  -a "$(grep -cx -e --hook "$TMP/cli.args")" -eq 1 -a "$(grep -A1 -x -e --endpoint "$TMP/cli.args" | tail -1)" = "http://x/api/v1"
key_env_only() { [ "$(cat "$TMP/cli.key")" = "sekrit-key" ] && ! grep -q sekrit-key "$TMP/cli.args" && ! grep -qx -e --api-key "$TMP/cli.args"; }
assert "ostra: api key reaches the CLI through env only, absent from argv" key_env_only
assert "ostra: meta is typed JSON on stdin (numbers stay numbers)" \
  test "$(jq -r '(.cost_usd|type) + (.tok_out|type) + .trigger + .source' "$TMP/cli.stdin")" = "numbernumbercc-turn-endclaude_code"
assert "ostra: meta values match the curl path" \
  test "$(jq -c '.tok_in, .tok_out, .cost_usd' "$TMP/cli.stdin" | paste -sd' ')" = "30 100 0.001215"

run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
check "ostra absent: curl fallback sends the event" '.trigger == "cc-tool-use" and .source == "claude_code"'
assert "curl: key on stdin config, never in argv" \
  bash -c "! grep -q 'k\$' '$SRV/argv.log' && grep -q 'X-API-Key: k' '$SRV/stdin.log'"

cli_run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}" CLI_RC=7
assert "ostra failing: exit 0" test "$RC" -eq 0
assert "ostra failing: failure logged in failed.log" grep -q "cc-tool-use ostra_exit=7\$" "$CACHE/failed.log"
no_key_in_log() { ! grep -q sekrit-key "$1"; }
assert "ostra failing: key not in the log" no_key_in_log "$CACHE/failed.log"

# ---- trigger resolution ----
sync_run() { run "${1:-cc-tool-use}" "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}" OSTRAKON_SYNC=1 "${@:2}"; }

# by slug, and the slug wins over a same-named trigger without slug
srv_reset "$(jq -c '. + [{id:"00000000-0000-4000-8000-0000000009aa", name:"cc-tool-use", slug:null}, {id:"00000000-0000-4000-8000-0000000009bb", name:"other", slug:"cc-tool-use"}] | map(select(.id != "'"$(uid "$(idx cc-tool-use)")"'"))' <<<"$(full_list)")"
sync_run
assert "resolve by slug (slug beats a name match)" test "$(cached_id cc-tool-use)" = 00000000-0000-4000-8000-0000000009bb
assert "resolve by slug: nothing created" test ! -e "$SRV/creates.log"
assert "resolve: the triggering event is not sent synchronously" test ! -e "$TMP/body.json"

# by name (slug null): the real situation of the original account
srv_reset "$(full_list x)"
sync_run
assert "resolve by exact name when slug is null: all 11 slugs map to their ids" \
  test "$(jq -c '.triggers | to_entries | map(.value) | sort | length' "$CACHE_FILE")" = 11 \
  -a "$(cached_id cc-tool-use)" = "$(uid "$(idx cc-tool-use)")" -a "$(cached_id cc-mcp-tool-use)" = "$(uid "$(idx cc-mcp-tool-use)")"
assert "resolve by name: nothing created" test ! -e "$SRV/creates.log"
assert "cache file is 0600" test "$(stat -c %a "$CACHE_FILE")" = 600
assert "cache dir is 0700" test "$(stat -c %a "$CACHE")" = 700
assert "cache is keyed by API URL (file name carries the hash)" test -e "$CACHE/triggers-${URL_HASH}.json"
assert "no leftover temp or lock files" bash -c "[ -z \"\$(ls -A '$CACHE' | grep -E '^\.(cache|list|page|body|created)|\.lock\$')\" ]"

# cache reused: next event sends straight away, without listing triggers
: >"$SRV/calls.log"
run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
check "cache reused: event sent" '.trigger == "cc-tool-use"'
assert "cache reused: no GET /triggers, event POSTed to the cached id" \
  test "$(cat "$SRV/calls.log")" = "POST /triggers/$(uid "$(idx cc-tool-use)")/events"

# creation when nothing matches
srv_reset '[]'
sync_run
assert "nothing matches: all 11 created once, name and slug set" \
  test "$(sort "$SRV/creates.log" | paste -sd' ')" = "$(printf '%s\n' "${SLUGS[@]}" | sort | paste -sd' ')" \
  -a "$(jq -c '[.[] | select(.name == .slug)] | length' "$SRV/triggers.json")" = 11
assert "created ids land in the cache" test "$(jq -c '.triggers | length' "$CACHE_FILE")" = 11

# no creation on network error, 401, 500, bad list, incomplete list
srv_reset '[]'; touch "$SRV/neterr"
sync_run
assert "network error: no creation, no cache" test ! -e "$SRV/creates.log" -a ! -e "$CACHE_FILE"
assert "network error: logged" grep -q "resolve error=list" "$CACHE/failed.log"
srv_reset '[]'; echo 401 >"$SRV/list_code"
sync_run
assert "HTTP 401: no creation, no cache" test ! -e "$SRV/creates.log" -a ! -e "$CACHE_FILE"
assert "HTTP 401: logged" grep -q "resolve error=list HTTP 401" "$CACHE/failed.log"
srv_reset '[]'; echo 500 >"$SRV/list_code"
sync_run
assert "HTTP 500: no creation" test ! -e "$SRV/creates.log" -a ! -e "$CACHE_FILE"
srv_reset "$(full_list | jq -c 'map(select(.name != "cc-skill-use" and .name != "cc-mcp-tool-use"))')"; touch "$SRV/paged"; echo 500 >"$SRV/page2_code"
sync_run
assert "incomplete list (page 2 fails): no creation, no cache" test ! -e "$SRV/creates.log" -a ! -e "$CACHE_FILE"
srv_reset '[]'; echo '' >/dev/null
assert "after a failed resolve the retry is throttled (no second GET)" bash -c "
  rm -rf '$SRV'; mkdir -p '$SRV'; echo '[]' >'$SRV/triggers.json'; touch '$SRV/neterr'
  for i in 1 2; do env -i PATH='$TMP/bin:$NOCLI_PATH' HOME='$TMP/home' SRV='$SRV' OSTRAKON_SYNC=1 CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k bash '$HOOK' cc-tool-use </dev/null; done
  [ \"\$(grep -c 'GET /triggers' '$SRV/calls.log')\" = 1 ]"

# pagination: ids on page 2 are found, nothing created
srv_reset "$(full_list x)"; touch "$SRV/paged"
sync_run
assert "cursor pagination: the 11 slugs resolve across pages, nothing created" \
  test "$(jq -c '.triggers | length' "$CACHE_FILE")" = 11 -a ! -e "$SRV/creates.log" \
  -a "$(grep -c 'GET /triggers?cursor=c2' "$SRV/calls.log")" = 1

# 409 on create: re-list, take the existing id, no duplicate
srv_reset "$(full_list | jq -c 'map(select(.name != "cc-compact"))')"; touch "$SRV/post409"
sync_run
assert "409 on create: re-list resolves the slug" test "$(cached_id cc-compact)" != "" -a ! -e "$SRV/creates.log" \
  -a "$(grep -c 'GET /triggers' "$SRV/calls.log")" = 2

# stale cache (TTL): still used, refreshed in the background (sync here)
srv_reset "$(full_list)"; seed_cache 90000
: >"$SRV/calls.log"
run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}" OSTRAKON_SYNC=1
check "stale cache: event still sent with the cached id" '.trigger == "cc-tool-use"'
assert "stale cache: refreshed from the account" test "$(jq -r '.fetched_at' "$CACHE_FILE")" -gt "$(( $(date +%s) - 60 ))"

# invalidation: ostra logged HTTP 404 for the cached id after the cache was written
srv_reset "$(full_list | jq -c 'map(if .name == "cc-tool-use" then .id = "00000000-0000-4000-8000-000000000777" else . end)')"
seed_cache 100
mkdir -p "$CACHE"; printf '%s trigger=%s error=HTTP 404: not found\n' "$(date -Is)" "$(uid "$(idx cc-tool-use)")" >"$CACHE/failed.log"
cp "$CACHE/failed.log" "$TMP/failed.keep"
cli_run_keep() { rm -f "$TMP/body.json" "$TMP"/cli.*; printf '%s' "$2" | env -i PATH="$TMP/clibin-ostra:$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" SRV="$SRV" "${export_cli[@]}" OSTRAKON_SYNC=1 CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k bash "$HOOK" "$1"; RC=$?; }
cli_run_keep cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
assert "404 in the fail log: cache purged and re-resolved to the new id" \
  test "$RC" -eq 0 -a "$(cached_id cc-tool-use)" = 00000000-0000-4000-8000-000000000777
assert "404 in the fail log: the doomed event is not sent" test ! -e "$TMP/cli.who"
cli_run_keep cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
assert "after re-resolution the old 404 line no longer invalidates (no loop)" \
  test "$(cat "$TMP/cli.who")" = ostra -a "$(sed -n 3p "$TMP/cli.args")" = 00000000-0000-4000-8000-000000000777 -o "$(sed -n 2p "$TMP/cli.args")" = 00000000-0000-4000-8000-000000000777

# invalidation on the curl path: 404 purges
srv_reset "$(full_list)"; seed_cache 100; echo 404 >"$SRV/event_code"
run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}" OSTRAKON_SYNC=1
curl_404_ok() { grep -q "cc-tool-use http=404" "$CACHE/failed.log" && [ "$(jq -r '.fetched_at' "$CACHE_FILE")" -gt "$(( $(date +%s) - 60 ))" ]; }
assert "curl 404: logged, cache purged and re-resolved (fetched_at renewed)" curl_404_ok

# concurrency: two hooks on a cold cache create each trigger once
srv_reset '[]'; echo 1 >"$SRV/delay"
for i in 1 2 3; do
  printf '{"cwd":"%s","tool_name":"Read"}' "$CWD_NOGIT" | env -i PATH="$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" SRV="$SRV" OSTRAKON_SYNC=1 \
    CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k bash "$HOOK" cc-tool-use &
done
wait
assert "parallel cold hooks: one creation per slug (11, not 33)" \
  test "$(n_lines "$SRV/creates.log")" = 11 -a "$(sort "$SRV/creates.log" | uniq -d | wc -l | tr -d ' ')" = 0
assert "parallel cold hooks: a single resolver listed" test "$(grep -c 'GET /triggers' "$SRV/calls.log")" = 1

# detached resolver (default mode): the hook returns at once, event dropped, cache warms up
srv_reset "$(full_list x)"; echo 1 >"$SRV/delay"
start=$(date +%s.%N)
run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
elapsed=$(awk -v a="$start" -v b="$(date +%s.%N)" 'BEGIN{printf "%.2f", b-a}')
assert "detached resolver: hook returns in under 0.8 s while the API takes 1 s" test "$RC" -eq 0 && awk -v e="$elapsed" 'BEGIN{exit !(e < 0.8)}'
assert "detached resolver: first event dropped" test ! -e "$TMP/body.json"
for _ in $(seq 1 60); do [ -s "$CACHE_FILE" ] && break; read -r -t 0.2 <> <(:) || true; done
assert "detached resolver: cache appears (bounded wait)" test -s "$CACHE_FILE" -a "$(cached_id cc-tool-use)" = "$(uid "$(idx cc-tool-use)")"

# ---- domain ----
srv_reset; seed_cache
run cc-tool-use "{\"cwd\":\"/srv/work/github.com/acme/widget/sub\",\"tool_name\":\"Read\"}"
check "domain default: project:<repo> from the github.com layout" '.domain == "project:widget"'
run cc-tool-use "{\"cwd\":\"$TMP/repo\",\"tool_name\":\"Read\"}" GIT_CONFIG_GLOBAL=/dev/null
check "domain default: project:<git top-level name> in any git checkout" '.domain == "project:repo"'
run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
check "domain default: unknown outside a repo" '.domain == "unknown"'
run cc-tool-use "{\"cwd\":\"/srv/u/notes/notes\",\"tool_name\":\"Read\"}"
check "domain default: no notes or course presumption" '.domain == "unknown"'
run cc-tool-use "{\"cwd\":\"/srv/u/notes/notes\",\"tool_name\":\"Read\"}" CLAUDE_PLUGIN_OPTION_DOMAIN_RULES='/srv/u/notes=notes;/srv/u/courses/={rel:2}'
check "domain_rules: prefix to fixed domain" '.domain == "notes"'
run cc-tool-use "{\"cwd\":\"/srv/u/courses/y1/mod/tp1/deep\",\"tool_name\":\"Read\"}" CLAUDE_PLUGIN_OPTION_DOMAIN_RULES='/srv/u/notes=notes;/srv/u/courses=course:{rel:3}'
check "domain_rules: {rel:N} takes N path segments below the prefix" '.domain == "course:y1/mod/tp1"'
run cc-tool-use "{\"cwd\":\"/srv/u/courses/y1\",\"tool_name\":\"Read\"}" CLAUDE_PLUGIN_OPTION_DOMAIN_RULES='/srv/u/courses=course:{rel:3}'
check "domain_rules: too few segments skips the rule" '.domain == "unknown"'
run cc-tool-use "{\"cwd\":\"/srv/u/notesx\",\"tool_name\":\"Read\"}" CLAUDE_PLUGIN_OPTION_DOMAIN_RULES='/srv/u/notes=notes'
check "domain_rules: prefix matches on a path boundary only" '.domain == "unknown"'

# ---- watch_paths: file-write.sh silent without the option, label and glob with it ----
FW="$HERE/../hooks/ostrakon/file-write.sh"
seed_fw_cache() { # seed_cache plus a cc-file-write id
  seed_cache
  jq -c '.triggers["cc-file-write"] = "00000000-0000-4000-8000-000000000999"' "$CACHE_FILE" >"$CACHE_FILE.n" && mv "$CACHE_FILE.n" "$CACHE_FILE"
}
fw() { # fw <file_path> [extra env ...]; leaves the body in $TMP/body.json
  local file="$1"; shift
  rm -f "$TMP/body.json"
  printf '{"cwd":"%s","tool_name":"Write","tool_input":{"file_path":"%s"}}' "$TMP" "$file" | env -i PATH="$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" CAPTURE="$TMP/body.json" SRV="$SRV" \
    CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k "$@" bash "$FW"
  RC=$?
}
srv_reset; seed_fw_cache
fw /n/v/a.md WATCH_PATHS=/n/v=notes:*.md
assert "file-write: ignores a WATCH_PATHS environment variable (opt-in by option only)" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
fw /n/v/a.md
assert "file-write: no watch_paths option: nothing sent" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
fw /n/v/a.md CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md'
check "file-write: matching prefix and glob sends cc-file-write with the label" '.trigger == "cc-file-write" and .label == "notes" and .file == "a.md"'
fw /n/v/a.txt CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md'
assert "file-write: glob mismatch: nothing sent" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
fw /n/v/sub/dir/a.txt CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes'
check "file-write: no glob means every file, nested" '.trigger == "cc-file-write" and .label == "notes"'
fw /n/other/a.md CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md'
assert "file-write: outside every prefix: nothing sent" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
fw /n/vx/a.md CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md'
assert "file-write: prefix matches on a path boundary only" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
fw /n/d/a.txt CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md;/n/d=docs'
check "file-write: several entries separated by ';'" '.label == "docs"'
fw /n/v/a.txt CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md
/n/v=all'
assert "file-write: first matching prefix wins even when its glob rejects the file" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
fw /n/v/a.md CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md
/n/v=all'
check "file-write: newline separated entries, first match wins" '.label == "notes"'
run cc-tool-use "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"Read\"}"
check "other triggers carry no label" 'has("label") | not'

# cc-file-write trigger on demand: not resolved or created without watch_paths
srv_reset '[]'
sync_run
assert "no watch_paths: 11 triggers created, no cc-file-write" \
  test "$(n_lines "$SRV/creates.log")" = 11 -a "$(grep -c '^cc-file-write$' "$SRV/creates.log")" = 0
srv_reset '[]'
sync_run cc-tool-use CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes'
assert "watch_paths set: cc-file-write is created too (12 triggers)" \
  test "$(n_lines "$SRV/creates.log")" = 12 -a "$(grep -c '^cc-file-write$' "$SRV/creates.log")" = 1
srv_reset "$(full_list)"; seed_cache
: >"$SRV/calls.log"
sync_run cc-file-write CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes'
assert "watch_paths added to a complete 11-slug cache: first cc-file-write fire re-resolves and caches cc-file-write" \
  test -n "$(cached_id cc-file-write)" -a "$(grep -c 'POST /triggers$' "$SRV/calls.log")" = 1

# task completion: only status completed is sent
srv_reset; seed_cache
run cc-task-complete "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"TaskUpdate\",\"tool_input\":{\"taskId\":\"1\",\"status\":\"in_progress\"}}"
assert "task-complete: TaskUpdate not completed is ignored" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
run cc-task-complete "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"TaskUpdate\",\"tool_input\":{\"taskId\":\"1\",\"subject\":\"x\"}}"
assert "task-complete: TaskUpdate without status is ignored" test "$RC" -eq 0 -a ! -e "$TMP/body.json"
run cc-task-complete "{\"cwd\":\"$CWD_NOGIT\",\"tool_name\":\"TaskUpdate\",\"tool_input\":{\"taskId\":\"1\",\"status\":\"completed\"}}"
check "task-complete: status completed sends cc-task-complete" '.trigger == "cc-task-complete" and .tool == "TaskUpdate"'
rm -f "$TMP/body.json"
printf '{"cwd":"%s","tool_name":"TaskUpdate","tool_input":{"status":"pending"}}' "$CWD_NOGIT" | env -i PATH="$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" CAPTURE="$TMP/body.json" SRV="$SRV" \
  CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k bash "$HERE/../hooks/ostrakon/task-complete.sh"
assert "task-complete.sh: pending update sends nothing, exit 0" test "$?" -eq 0 -a ! -e "$TMP/body.json"

# ---- config errors: api_url scheme, SessionStart message, persisted 403 ----
# hook_env <extra env ...> <command...>: stdin passes through, same sandboxed env as run()
hook_env() {
  env -i PATH="$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" SRV="$SRV" \
    CLAUDE_PLUGIN_OPTION_API_URL=http://x CLAUDE_PLUGIN_OPTION_API_KEY=k "$@"
}
SECRET=test-api-key-not-a-secret
jqt() { jq -e "$@" >/dev/null; }

# api_url without a scheme gets https://; an explicit http:// is kept
srv_reset "$(full_list)"
printf '{"cwd":"%s","tool_name":"Read"}' "$CWD_NOGIT" | hook_env OSTRAKON_SYNC=1 CLAUDE_PLUGIN_OPTION_API_URL=ostra.example.com/api/v1/ bash "$HOOK" cc-tool-use
assert "api_url without scheme: https:// added (resolver)" grep -q 'https://ostra.example.com/api/v1/triggers' "$SRV/urls.log"
assert "api_url without scheme: never plain http" test "$(grep -c "http://" "$SRV/urls.log")" = 0
srv_reset
URL_HASH2=$(printf '%s' "https://ostra.example.com" | { sha256sum 2>/dev/null || cksum; } | cut -c1-16 | tr -d ' ')
mkdir -p "$CACHE"; chmod 700 "$CACHE"
MAP=$(for i in "${!SLUGS[@]}"; do jq -cn --arg s "${SLUGS[$i]}" --arg id "$(uid "$i")" '{($s):$id}'; done | jq -sc add)
jq -cn --argjson m "$MAP" --argjson t "$(date +%s)" '{api:"https://ostra.example.com", fetched_at:$t, triggers:$m}' >"$CACHE/triggers-${URL_HASH2}.json"
printf '{"cwd":"%s","tool_name":"Read"}' "$CWD_NOGIT" | hook_env CLAUDE_PLUGIN_OPTION_API_URL=ostra.example.com bash "$HOOK" cc-tool-use
assert "api_url without scheme: https:// added (event send, same cache as the explicit https URL)" grep -q 'https://ostra.example.com/api/v1/triggers/.*/events' "$SRV/urls.log"
srv_reset; seed_cache
printf '{"cwd":"%s","tool_name":"Read"}' "$CWD_NOGIT" | hook_env bash "$HOOK" cc-tool-use
assert "api_url http:// explicit: kept" grep -q 'http://x/api/v1/triggers/.*/events' "$SRV/urls.log"

# SessionStart check: 301 -> readable cause, once per session
srv_reset; echo 301 >"$SRV/list_code"
OUT=$(hook_env CLAUDE_PLUGIN_OPTION_API_KEY=$SECRET bash "$HOOK" --check sess1 </dev/null); RC=$?
assert "check 301: exit 0" test "$RC" -eq 0
assert "check 301: systemMessage says api_url redirects, use https://" jqt '.systemMessage | test("api_url redirige") and test("https://")' <<<"$OUT"
assert "check: no secret in the message" test "${OUT#*"$SECRET"}" = "$OUT"
OUT=$(hook_env bash "$HOOK" --check sess1 </dev/null)
assert "check: second call in the same session is silent" test -z "$OUT"
OUT=$(hook_env bash "$HOOK" --check sess2 </dev/null)
assert "check: a new session warns again while it still fails" test -n "$OUT"

# 401 and network error
srv_reset; echo 401 >"$SRV/list_code"
OUT=$(hook_env bash "$HOOK" --check s401 </dev/null)
assert "check 401: key refused" jqt '.systemMessage | test("cle API refusee")' <<<"$OUT"
srv_reset; : >"$SRV/neterr"
OUT=$(hook_env bash "$HOOK" --check snet </dev/null)
assert "check network error: API unreachable" jqt '.systemMessage | test("injoignable")' <<<"$OUT"

# healthy setup: nothing on stdout, no request when the trigger cache is fresh
srv_reset; seed_cache
OUT=$(hook_env bash "$HOOK" --check sok </dev/null)
assert "check healthy: silent" test -z "$OUT"
assert "check healthy: no request with a fresh trigger cache" test "$(n_lines "$SRV/calls.log")" = 0

# 403 on event send (curl sender): persisted (0600, no secret), shown at the next SessionStart
srv_reset; seed_cache; echo 403 >"$SRV/event_code"
printf '{"cwd":"%s","tool_name":"Read"}' "$CWD_NOGIT" | hook_env CLAUDE_PLUGIN_OPTION_API_KEY=$SECRET bash "$HOOK" cc-tool-use
RC=$?
STATE=$(ls "$CACHE"/event-fail-*.json 2>/dev/null | head -n 1)
assert "event 403: hook still exits 0" test "$RC" -eq 0
assert "event 403: state file written with mode 600" test -n "$STATE" -a "$(stat -c %a "${STATE:-/nonexistent}" 2>/dev/null)" = 600
assert "event 403: no secret in the state file" test -n "$STATE" -a "$(grep -c "$SECRET" "${STATE:-/nonexistent}" 2>/dev/null)" = 0
OUT=$(hook_env CLAUDE_PLUGIN_OPTION_API_KEY=$SECRET bash "$HOOK" --check s403 </dev/null)
assert "event 403: next SessionStart names the missing trigger:hit scope" jqt '.systemMessage | test("trigger:hit")' <<<"$OUT"
assert "event 403: message has no secret" test "${OUT#*"$SECRET"}" = "$OUT"
assert "event 403: state consumed once shown" test ! -e "${STATE:-/nonexistent}"
OUT=$(hook_env bash "$HOOK" --check s403b </dev/null)
assert "event 403: shown once (nothing new)" test -z "$OUT"
rm -f "$SRV/event_code"
printf '{"cwd":"%s","tool_name":"Read"}' "$CWD_NOGIT" | hook_env bash "$HOOK" cc-tool-use
assert "event ok after a failure: no state left" test -z "$(ls "$CACHE"/event-fail-*.json 2>/dev/null)"

# 403 seen only by ostra (failure log): same warning. A stale line present before the
# first check (no event-seen stamp, e.g. after an update) is history: silent, then baseline.
srv_reset; seed_cache
printf '%s trigger=%s error=HTTP 403: forbidden\n' "$(date -Is -d '-1 hour')" "$(uid 3)" >"$CACHE/failed.log"
OUT=$(hook_env bash "$HOOK" --check sold </dev/null)
assert "failure log: old 403 present at first run (no stamp) is not shown" test -z "$OUT"
assert "failure log: first run creates the event-seen stamp" test -n "$(ls "$CACHE"/event-seen-* 2>/dev/null)"
printf '%s trigger=%s error=HTTP 403: forbidden\n' "$(date -Is -d '-30 minutes')" "$(uid 3)" >>"$CACHE/failed.log"
OUT=$(hook_env bash "$HOOK" --check scli </dev/null)
assert "event 403 from the ostra failure log: warns" jqt '.systemMessage | test("trigger:hit")' <<<"$OUT"
OUT=$(hook_env bash "$HOOK" --check scli2 </dev/null)
assert "event 403 from the failure log: not repeated" test -z "$OUT"

# code parsed after error=HTTP / http= only, never from inside the trigger UUID
printf '%s trigger=3f4012ab-1111-4222-8333-444455556666 error=HTTP 403\n' "$(date -Is -d '+20 seconds')" >>"$CACHE/failed.log"
OUT=$(hook_env bash "$HOOK" --check suuid1 </dev/null)
assert "failure log: UUID holding 401 + HTTP 403 gives the 403 message" jqt '.systemMessage | test("trigger:hit") and (test("refusee") | not)' <<<"$OUT"
printf '%s trigger=3f3012ab-1111-4222-8333-444455556666 error=HTTP 401\n' "$(date -Is -d '+30 seconds')" >>"$CACHE/failed.log"
OUT=$(hook_env bash "$HOOK" --check suuid2 </dev/null)
assert "failure log: UUID holding 30x + HTTP 401 gives the 401 message" jqt '.systemMessage | test("cle API refusee") and (test("redirige") | not)' <<<"$OUT"
printf '%s cc-tool-use http=403\n' "$(date -Is -d '+40 seconds')" >>"$CACHE/failed.log"
OUT=$(hook_env bash "$HOOK" --check suuid3 </dev/null)
assert "failure log: http=403 form parsed too" jqt '.systemMessage | test("trigger:hit")' <<<"$OUT"

# SessionStart purges old warned-* markers, keeps recent ones
mkdir -p "$CACHE"
: >"$CACHE/warned-old"; touch -d '3 days ago' "$CACHE/warned-old"; : >"$CACHE/warned-new"
printf '{"session_id":"spurge","source":"resume","cwd":"%s"}' "$CWD_NOGIT" | hook_env bash "$HERE/../hooks/ostrakon/session-start.sh" >/dev/null
assert "session-start: old warned-* purged" test ! -e "$CACHE/warned-old"
assert "session-start: recent warned-* kept" test -e "$CACHE/warned-new"

# SessionStart hook end to end: JSON systemMessage on stdout, exit 0, hooks.json is synchronous
srv_reset; echo 301 >"$SRV/list_code"
OUT=$(printf '{"session_id":"s9","source":"startup","cwd":"%s"}' "$CWD_NOGIT" | hook_env bash "$HERE/../hooks/ostrakon/session-start.sh"); RC=$?
assert "session-start.sh: exit 0" test "$RC" -eq 0
assert "session-start.sh: stdout is a systemMessage JSON" jqt '.systemMessage | length > 0' <<<"$OUT"
assert "hooks.json: SessionStart is not async and has a short timeout" \
  jqt '.hooks.SessionStart[0].hooks[0] | (.async // false) == false and .timeout <= 10' "$HERE/../hooks/hooks.json"

# ---- privacy: detail presets, per-field overrides, invalid values ----
srv_reset; seed_cache
PRIV_REPO="$TMP/priv/proj"; mkdir -p "$PRIV_REPO/sub/deep"; git -C "$PRIV_REPO" init -q 2>/dev/null
PP="{\"cwd\":\"$PRIV_REPO/sub\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$PRIV_REPO/sub/deep/a.txt\"}}"
GC=GIT_CONFIG_GLOBAL=/dev/null
run cc-tool-use "$PP" $GC
check "detail default (minimal): cwd root name, file name, host and user sent" \
  ".cwd == \"proj\" and .file == \"a.txt\" and (.host | length > 0) and (.user | length > 0)"
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_DETAIL=minimal
check "detail=minimal" '.cwd == "proj" and .file == "a.txt"'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_DETAIL=paths
check "detail=paths: relative to the git root" '.cwd == "sub" and .file == "sub/deep/a.txt" and has("host") and has("user")'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_DETAIL=full
check "detail=full: full paths" ".cwd == \"$PRIV_REPO/sub\" and .file == \"$PRIV_REPO/sub/deep/a.txt\""
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_DETAIL=full CLAUDE_PLUGIN_OPTION_CWD=none
check "override cwd=none: field absent, file still full" 'has("cwd") | not' 
check "override cwd=none keeps file" ".file == \"$PRIV_REPO/sub/deep/a.txt\""
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_FILE=none
check "override file=none: field absent, cwd stays minimal" '(has("file") | not) and .cwd == "proj"'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_CWD=relative CLAUDE_PLUGIN_OPTION_FILE=relative
check "override cwd/file=relative over minimal" '.cwd == "sub" and .file == "sub/deep/a.txt"'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_HOST=off
check "override host=off: field absent, user kept" '(has("host") | not) and has("user")'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_USER=off
check "override user=off: field absent, host kept" '(has("user") | not) and has("host")'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_DETAIL=bogus
check "invalid detail: falls back to minimal" '.cwd == "proj" and .file == "a.txt"'
run cc-tool-use "$PP" $GC CLAUDE_PLUGIN_OPTION_DETAIL=full CLAUDE_PLUGIN_OPTION_CWD=bogus
check "invalid cwd: falls back to the minimal value" '.cwd == "proj"'
OUT=$(hook_env CLAUDE_PLUGIN_OPTION_DETAIL=bogus bash "$HOOK" --check spriv1 </dev/null)
assert "invalid detail: SessionStart message names the option" jqt '.systemMessage | test("detail=.bogus.") and test("minimal")' <<<"$OUT"
OUT=$(hook_env CLAUDE_PLUGIN_OPTION_HOST=maybe bash "$HOOK" --check spriv2 </dev/null)
assert "invalid host: SessionStart message names the option" jqt '.systemMessage | test("host=.maybe.")' <<<"$OUT"
# domain and watch_paths still use the full path
run cc-tool-use "{\"cwd\":\"/srv/u/notes/x\",\"tool_name\":\"Read\"}" CLAUDE_PLUGIN_OPTION_DOMAIN_RULES='/srv/u/notes=notes'
check "privacy: domain_rules computed on the full cwd before reduction" '.domain == "notes" and .cwd == "x"'
srv_reset; seed_fw_cache
fw /n/v/a.md CLAUDE_PLUGIN_OPTION_WATCH_PATHS='/n/v=notes:*.md'
check "privacy: watch_paths matches the full path, file reduced to its name" '.label == "notes" and .file == "a.md"'

# no options: silent exit 0
printf '{}' | env -i PATH="$TMP/bin:$NOCLI_PATH" HOME="$TMP/home" SRV="$SRV" bash "$HOOK" cc-tool-use
assert "no api_url/api_key: exit 0, nothing happens" test "$?" -eq 0

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
