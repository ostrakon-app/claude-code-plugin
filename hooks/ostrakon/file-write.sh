#!/usr/bin/env bash
# Opt-in: tracks Edit/Write under the `watch_paths` option, entries
# `<prefix>=<label>[:<glob>]` separated by `;` or newlines, first matching prefix wins.
# The glob (when given) is matched against the file name. Without the option this hook
# exits silently and sends nothing. Always exits 0.
INPUT=$(cat)
RULES="${CLAUDE_PLUGIN_OPTION_WATCH_PATHS:-}"
[ -n "$RULES" ] || exit 0
FILE_PATH=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty' 2>/dev/null)
[ -n "$FILE_PATH" ] || exit 0

while IFS= read -r entry; do
  [[ "$entry" == *=* ]] || continue
  prefix="${entry%%=*}"; rest="${entry#*=}"; prefix="${prefix%/}"
  label="${rest%%:*}"; glob=""
  [[ "$rest" == *:* ]] && glob="${rest#*:}"
  [ -n "$prefix" ] && [ -n "$label" ] || continue
  [[ "$FILE_PATH" == "$prefix"/* ]] || continue
  # First matching prefix decides: the glob either accepts or rejects the file.
  # shellcheck disable=SC2053
  if [ -z "$glob" ] || [[ "${FILE_PATH##*/}" == $glob ]]; then
    printf '%s' "$INPUT" | OSTRAKON_FILE_LABEL="$label" "$(dirname "$0")/../ostrakon.sh" "cc-file-write"
  fi
  exit 0
done < <(printf '%s\n' "${RULES//;/$'\n'}")
exit 0
