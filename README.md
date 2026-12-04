<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./.github/assets/ostrakon-symbol-dark.svg">
  <img src="./.github/assets/ostrakon-symbol-light.svg" alt="Ostrakon" width="96">
</picture>

# Ostrakon plugin for Claude Code

Telemetry for [Ostrakon](https://github.com/ostrakon-app/ostrakon), the event and counter tracking
service.

[![Release](https://img.shields.io/github/v/release/ostrakon-app/claude-code-plugin?style=flat)](https://github.com/ostrakon-app/claude-code-plugin/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat)](./LICENSE)
[![Docs](https://img.shields.io/badge/docs-docs.ostrakon.dev-blue?style=flat)](https://docs.ostrakon.dev)

[Docs](https://docs.ostrakon.dev) · [Install](#install) · [Releases](https://github.com/ostrakon-app/claude-code-plugin/releases)

</div>

Each Claude Code hook sends one small event to your Ostrakon API: tool, session, turn,
subagent, token and cost counters.

> [!NOTE]
> Status: early.

## What it does

Hooks send events to 11 triggers: `cc-session-start`, `cc-session-stop`, `cc-turn-end`,
`cc-tool-use`, `cc-agent-spawn`, `cc-agent-stop`, `cc-compact`, `cc-task-complete`,
`cc-user-prompt`, `cc-skill-use`, `cc-mcp-tool-use`. A twelfth, `cc-file-write`, exists only when
you set `watch_paths`.

- The plugin finds each trigger by slug, then by exact name, and creates it when it does not exist.
  Ids are cached in `~/.cache/ostrakon/` (or `$XDG_CACHE_HOME/ostrakon/`).
- Hooks never block a turn and always exit 0. Without `api_url` and `api_key`, they do nothing.
- `cc-turn-end` and `cc-agent-stop` add the model, token counters and a cost estimate in USD. The
  estimate comes from a price table you can override with the `prices` option. A model missing from
  the table is sent without a cost.
- Each event carries a `domain`: `project:<repo>` by default, or your own path rules.
- A skill, `ostra`, teaches Claude to use the [`ostra`](https://github.com/ostrakon-app/ostra) CLI
  to read your triggers, events and stats. It reads by default and sends events only when you ask.

## Privacy

Every event carries these fields:

- `source` (always `claude_code`) and `trigger` (the trigger slug)
- `host` (hostname) and `user` (`$USER`), each can be turned off (see What is sent)
- `cwd`: the git root folder name by default (see What is sent for the other levels, up to the full
  path, 200 characters max)
- `tool`: the tool name, or the hook event name when there is no tool (first 100 characters)
- `file`: the file name of the tool call by default (see What is sent, up to the full path, 200
  characters max). For a Bash tool call, it holds the program name only, never its arguments.
- `session` (session id), `skill` (skill name, set by `cc-skill-use`) and `domain`

Some events add fields:

- `session_source`, `reason` and `agent_type`, when the Claude Code payload has them (for example
  `source` at session start, `reason` at session end, `agent_type` for subagents).
- `label` on `cc-file-write`: the label of the matching `watch_paths` entry.
- On `cc-turn-end` and `cc-agent-stop`: `session_label` (the `$OSTRAKON_SESSION_LABEL` variable) and
  `ticket`. `ticket` is `$OSTRAKON_TICKET`, else derived from the git branch name of the cwd when it
  starts with `<letters>-<number>`, uppercased: branch `abc-316` or `abc-316-fix-x` gives `ABC-316`.
- On the same two events, when the transcript can be read: `model` (the one with most output
  tokens), `tok_in`, `tok_out`, `tok_cache_read`, `tok_cache_write` and `cost_usd`.

Not sent: prompts, conversation content, command arguments, file contents. Events go only to the
`api_url` you configure.

## Requirements

- Claude Code.
- `jq`.
- An Ostrakon instance and an API key (create it in the web app: Settings, Developer, API keys).
  The key needs three scopes on all triggers, the "Plugin / telemetry" preset of the key creation
  dialog selects them: `trigger:read:*` (list and resolve the triggers by name), `trigger:create:*`
  (create a missing trigger, for example `cc-file-write` once `watch_paths` is set) and
  `trigger:hit:*` (send the events, also for triggers created after the key). `trigger:create:*`
  exists since Ostrakon API v0.8.9 (BEC-349); on an older API, give the key
  `trigger:manage:*` or create the triggers by hand. See the
  [API keys guide](https://github.com/ostrakon-app/ostrakon/blob/main/docs/guides/api-keys.md).
- A sender, tried in this order: [`ostra`](https://github.com/ostrakon-app/ostra) if it is on the
  `PATH` (`ostra events send <trigger-id> --hook ...`, detached, own failure log), else `curl`.

The key never appears in a command line. It goes through the `OSTRA_API_KEY` environment variable of
the `ostra` process (set by the hook, from the `api_key` option), or through the standard input of
`curl`.

## Install

```
/plugin marketplace add ostrakon-app/claude-code-plugin
/plugin install ostrakon@ostrakon-app
/plugin configure ostrakon
```

> [!WARNING]
> Claude Code keeps `api_key` in its credential store. Never commit the key.

<details>
<summary><b>Configuration</b></summary>

Set the options with `/plugin configure ostrakon`.

| Option | Use |
|--------|-----|
| `api_url` | Base URL of your Ostrakon instance, e.g. `https://ostrakon.example.com`. A trailing `/api/v1` is stripped. Without a scheme, `https://` is added; an explicit `http://` is kept (local self-host). Required. |
| `api_key` | API key. Required. |
| `detail` | Optional: `minimal` (default), `paths` or `full`, see What is sent. |
| `cwd`, `file` | Optional: `none`, `name`, `relative` or `full`. Wins over `detail` for that field. |
| `host`, `user` | Optional: `on` or `off`. Wins over `detail` for that field. |
| `domain_rules` | Your own domain rules, see Domain detection. Empty by default. |
| `watch_paths` | Your own watched paths, see Watched paths. Empty by default: nothing is sent for file writes and the `cc-file-write` trigger is not created. |
| `prices` | JSON merged over `hooks/prices.default.json`: `{"<model-id>":{"input":N,"output":N,"cache_read":N,"cache_write":N}}`, in USD per million tokens. A model missing from the table is sent without `cost_usd`. |

Environment variables read by the hooks:

| Variable | Use |
|----------|-----|
| `OSTRAKON_SESSION_LABEL` | Free label sent as `session_label` on turn and subagent end. |
| `OSTRAKON_TICKET` | Ticket id sent as `ticket`; when unset, taken from a `<prefix>-<n>` git branch of the cwd. |

</details>

<details>
<summary><b>Hooks</b></summary>

| Script | Event | Matcher |
|--------|-------|---------|
| `ostrakon/session-start.sh` | SessionStart | all |
| `ostrakon/user-prompt.sh` | UserPromptSubmit | all |
| `ostrakon/agent-spawn.sh` | SubagentStart | all |
| `ostrakon/agent-stop.sh` | SubagentStop | all |
| `ostrakon/session-stop.sh` | SessionEnd (sends `reason`) | all |
| `ostrakon/turn-end.sh` | Stop (trigger `cc-turn-end`) | all |
| `ostrakon/tool-use.sh` | PreToolUse | all |
| `ostrakon/mcp-tool-use.sh` | PreToolUse | `mcp__.*` |
| `ostrakon/compact.sh` | PreCompact | all |
| `ostrakon/file-write.sh` | PostToolUse | `Edit\|Write` (only under `watch_paths`, silent when unset) |
| `ostrakon/skill-use.sh` | PostToolUse | `Skill` |
| `ostrakon/task-complete.sh` | PostToolUse | `TaskUpdate` (only when the status is `completed`) |

All hooks are `async` except SessionStart, which has a 6 s timeout so its message can be shown. Each
event is sent with a 3 s timeout.

</details>

<details>
<summary><b>Triggers: resolution and cache</b></summary>

No trigger id is hard-coded. A detached resolver finds each one:

1. by `slug`;
2. else by exact `name` (an older account may have the right name and an empty slug);
3. else it creates it (`POST /triggers` with `name` and `slug` both set to the `cc-*` name).

Creation only happens after the full trigger list was read successfully (all pages, following the
cursor). A network error, a 401, an HTTP error or an incomplete list never creates anything, so a bad
day cannot produce duplicates. A `409` on creation triggers a new list and the existing trigger is
used.

Results are cached in `$XDG_CACHE_HOME/ostrakon/` (default `~/.cache/ostrakon/`), one
`triggers-<hash of api_url>.json` per API URL, mode 0600 in a 0700 directory, written atomically.

Why detached: a hook has a 3 s budget and must not block the turn, and a full list plus up to 12
creations (11 without `watch_paths`) can take longer. The hook only reads the cache. When a slug is
not cached (first run, purged cache) it starts the resolver in the background and drops that one
event. At worst one event per slug is lost at the very first fire, then the cache is warm. One
resolver runs at a time per API URL, and a resolve attempt that did not complete the cache is not
repeated for 60 s, so concurrent hooks produce a single resolution and no creation storm.

### Invalidation

- TTL: 24 h. An older cache is still used for sending and refreshed in the background.
- Unknown trigger: when a trigger was deleted or recreated, a send gets HTTP 404. With the `curl`
  sender the hook purges the cache on a 404 and re-resolves. With `ostra` (`--hook` detaches the
  send, so the hook does not see the status) the 404 appears in `failed.log` as
  `<ts> trigger=<uuid> error=HTTP 404: ...`; the next hook that finds such a line for its id, newer
  than the cache, purges the cache, starts the resolver and drops its event. This check needs GNU
  `date -d`; elsewhere only the TTL applies.
- Manual: `rm ~/.cache/ostrakon/triggers-*.json` (and `~/.cache/ostrakon/resolve-*.stamp` to skip the
  60 s throttle). The next event of each slug re-resolves.

</details>

<details>
<summary><b>What is sent</b></summary>

Every event carries: `source`, `trigger`, `tool` (the program name only for Bash, never its
arguments), `session`, `skill`, `domain`, plus the usage counters below for `cc-turn-end` and
`cc-agent-stop`. Four fields depend on the `detail` preset:

| Preset | `cwd` | `file` | `host` | `user` |
|--------|-------|--------|--------|--------|
| `minimal` (default) | git root folder name (else last path segment) | file name | hostname | `$USER` |
| `paths` | relative to the git root (`.` at the root; last segment outside a repo) | relative to the git root (file name when outside it) | hostname | `$USER` |
| `full` | full path, 200 chars max | full path, 200 chars max | hostname | `$USER` |

Per-field options win over the preset: `cwd` and `file` take `none`, `name`, `relative` or `full`;
`host` and `user` take `on` or `off`. `none` and `off` omit the field from the metadata (no empty
string). An invalid value shows an error at SessionStart and that field falls back to its `minimal`
value.

Before 0.7.0 the behavior was `full`: set `detail = full` to keep the current views that rely on full
paths. `domain_rules`, the default `project:<repo>` domain and `watch_paths` are computed on the full
local path before any reduction, so they are not affected by these options.

</details>

<details>
<summary><b>API key scopes</b></summary>

Create the key in the web app (Settings, Developer, API keys). The "Plugin / telemetry" preset of the
key creation dialog selects the three scopes below on all triggers:

| Scope | Used for |
|-------|----------|
| `trigger:read:*` | List the triggers and resolve them by name. |
| `trigger:create:*` | Create a missing trigger, for example `cc-file-write` once `watch_paths` is set. |
| `trigger:hit:*` | Send the events. The wildcard also covers triggers created after the key. |

Creating a trigger (`POST /triggers`) is accepted with `trigger:create:*` or `trigger:manage:*`.
`create` only works on the `*` target and implies no other action: it does not give `read` nor `hit`,
so the key still needs `trigger:read:*` and `trigger:hit:*`. `trigger:manage:*` alone is enough for
everything: it implies create, read and hit (and also write, delete, stats, share, admin, transfer),
which is more than the plugin needs. See the
[API keys guide](https://github.com/ostrakon-app/ostrakon/blob/main/docs/guides/api-keys.md).

Without `trigger:read:*` the plugin cannot resolve the triggers (403 at SessionStart, see Config error
messages). Without `trigger:hit:*` the events are refused (403 on send).

</details>

<details>
<summary><b>Domain detection</b></summary>

The `domain` is `project:<repo>`: the `<repo>` of a `.../github.com/<owner>/<repo>/...` path, else the
name of the git top-level directory of the cwd, else `unknown`. Nothing else is assumed.

`domain_rules` adds your own rules, evaluated first. Format: `<path-prefix>=<domain>` entries
separated by `;` or newlines, first match wins, the prefix matches on a path boundary. `{rel:N}` in
the domain is replaced by the first N path segments below the prefix; the rule is skipped when there
are fewer.

```
/home/me/notes=notes;/home/me/courses=course:{rel:3}
```

With that, a cwd of `/home/me/courses/y1/algo/tp2/src` gets `course:y1/algo/tp2`.

</details>

<details>
<summary><b>Watched paths</b></summary>

Without `watch_paths`, file writes are not tracked at all. Format: `<prefix>=<label>[:<glob>]` entries
separated by `;` or newlines. The first prefix that matches (on a path boundary) wins; the optional
glob is matched against the file name, no glob means every file. An Edit or Write that qualifies sends
`cc-file-write` with `label` in the metadata.

```
/home/me/notes=notes:*.md;/home/me/docs=docs
```

Here `.md` files under `/home/me/notes` get `label=notes`, any file under `/home/me/docs` gets
`label=docs`.

</details>

<details>
<summary><b>Config error messages</b></summary>

A wrong config would lose events silently, so the SessionStart hook prints one short message in the
session (JSON `systemMessage`), once per session, with the cause. The messages are in French, as in
the code:

| Cause | Message |
|-------|---------|
| `api_url` answers with a redirect (3xx), usually `http://` on an https server | `api_url redirige (HTTP 301): mets https:// dans l'option api_url` |
| API key refused (401) | `cle API refusee (401): verifie api_key` |
| Key without the scope to list triggers (403) | `cle sans scope pour lister les triggers (403)` |
| Key without the `trigger:hit` scope, seen on an event send (403) | `cle sans scope trigger:hit (403 a l'envoi): les events sont perdus` |
| API unreachable | `API injoignable: verifie api_url et le reseau` |

The trigger list is probed (3 s budget) only when the trigger cache is missing or stale, so a working
setup costs no request. A send failure (3xx, 401, 403) is remembered: the `curl` sender writes
`event-fail-<hash>.json` (0600, code, trigger slug and timestamp, no key), and for `ostra` the last
such line of `failed.log` is used. It shows at the next SessionStart, then is consumed. The hook
always exits 0.

</details>

<details>
<summary><b>Turn and agent usage</b></summary>

`cc-turn-end` (Stop, reads `transcript_path`) and `cc-agent-stop` (SubagentStop, reads
`agent_transcript_path`) add `model` (the one with most output tokens), `tok_in`, `tok_out`,
`tok_cache_read`, `tok_cache_write`, `cost_usd`, `session_label` and `ticket` to the metadata.
Counters and ids only, no conversation content.

The turn is the assistant lines after the last user prompt, deduplicated by `message.id` (last line
wins), summed per model. `cost_usd` uses the 5 minute cache write price and is omitted when any model
of the turn is not in the price table. If the transcript still ends on a tool result (async write),
the read is retried 3 times, 0.3 s apart, then sent as is.

</details>

## Skill and workflow

- `ostra`: how to use the [Ostrakon CLI](https://github.com/ostrakon-app/ostra) (install, auth,
  trigger ids, read-only stats and events queries, `events send` only on request).

<details>
<summary><b>Local state</b></summary>

All under `$XDG_CACHE_HOME/ostrakon/` (default `~/.cache/ostrakon/`):

- `triggers-<hash>.json`: trigger id cache, see above.
- `session-<id>.jsonl`: per-session counters for a statusline (truncated on `startup` and `clear`
  only), files older than a day are pruned at session start.
- `failed.log`: the one failure log, for every sender, last 200 lines kept, no payload, no key. With
  `ostra` a line is `<ts> trigger=<uuid> error=<message>`, plus `<ts> <slug> ostra_exit=<n>` if the
  CLI itself fails to run. With `curl` it is `<ts> <slug> http=<code>` or `curl_exit=<n>`. Resolver
  problems are `<ts> resolve error=...`.

</details>

<details>
<summary><b>Tests</b></summary>

`bash tests/run.sh` runs against synthetic transcripts in `tests/fixtures/`, a fake `curl` that plays
the API (no network, no real account) and a stub `ostra` that records its arguments and checks the
key is absent from them.

</details>

## Related

- [ostrakon-app/ostrakon](https://github.com/ostrakon-app/ostrakon): server and web app
- [ostrakon-app/ostra](https://github.com/ostrakon-app/ostra): CLI
- [Ostrakon docs](https://github.com/ostrakon-app/ostrakon/blob/main/docs/index.md)

## Licence

MIT, see [LICENSE](./LICENSE).

Contributing: [CONTRIBUTING.md](./CONTRIBUTING.md). Security: [SECURITY.md](./SECURITY.md).
