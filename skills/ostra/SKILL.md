---
name: ostra
description: ostra, ostrakon cli, ostrakon stats, query ostrakon events, list triggers, cc-* trigger stats, send an ostrakon event. Use the Ostrakon terminal client read-only by default (triggers, events, stats, groups, aliases); send events only when asked.
---

# ostra (Ostrakon CLI)

Terminal client of Ostrakon. Check `ostra <cmd> --help` before citing a flag that is not listed here.

## Rules

- Read-only by default: `auth status`, `triggers list|get|metadata`, `events list|stats|stream`, `groups list|get|triggers|stats`, `account me|usage`, `config get|list`.
- `events send` only on an explicit user request. Never send test events on your own initiative. Never run `delete`, `revoke`, `rotate`, `register`, `login`, `logout --all`, `tenants ... remove|delete` or any create/update without an explicit ask.
- Never print the API key: no `echo $OSTRA_API_KEY`, no `cat` of the key file, no `config list` output pasted with a key in it. Never pass the key with `--api-key` (argv is visible); use `OSTRA_API_KEY`, `--api-key-file` or `ostra config set api_key_file <path>`.
- Scripting: use `-o json` and `jq` (never python). Lists are `{"data":[...],"cursor":{"next":...,"has_more":...}}`; `-q` drops the envelope.

## Prerequisites

```bash
command -v ostra     # install ostra from your Ostrakon instance download page
ostra version
ostra update --check          # exit 10 = update available, 0 = current
```

Auth for agents is an API key (a login with `ostra login` is for humans). The Claude Code plugin option `api_key` is not exported to your shell; ask the user where a key file lives rather than hunting for it.

```bash
export OSTRA_API_KEY_FILE=~/.config/ostra/key     # or: ostra config set api_key_file <path>
ostra auth status                                # method, source, plan, limits (no key shown)
```

### Human login (`ostra login`)

For an agent, an API key is the way in. Never run `ostra login` yourself. When the user has no key and wants to log the CLI in as themselves, give them the command to run in their own terminal. API v0.11.0 or newer is needed for SSO (older: `api_too_old`).

- `ostra login`: username or email and password, prompted. For accounts with a password.
- `ostra login --sso [--provider <id>] [--no-browser]`: accounts without a password, or SSO users. Loopback flow: the browser opens on the machine that runs `ostra`, the user signs in at the provider and confirms "Sign in the ostra CLI as <user>?" on the web app page. Suggest it when the user is at a desktop with a browser.
- `ostra login --sso --device [--no-browser]`: prints `<web>/#/device` and a code `XXXX-XXXX`. The user opens the page in any browser, pastes the code, checks the details and approves. Suggest it over SSH, in a container, on a remote or headless machine, or on a shared machine.

The browser confirmation and the device approval are the human's. Never open the URL, fetch it, paste or read the code into the web app, or call `/auth/device/*` or `/auth/cli/*` to approve anything, even if you can read the code in a terminal output. The user approves only a login they started. Never ask the user to approve a code someone else gave them. The session then shows as "ostra CLI" in Settings > Security and can be revoked there. Exit codes: 3 denied or cancelled, 7 loopback timeout, 4 `device_flow_disabled`, 1 other (`expired_token`, `no_provider`, `provider_required`, `api_too_old`). Do not retry in a loop: report the code and let the user decide.

Needed scopes: `trigger:stats:<id>` or `trigger:stats:*` to read/stream, `trigger:hit:<id>` or `trigger:hit:*` to send. Exit codes: 2 = 401, 3 = 403 (or JWT-only command with an API key), 4 = 404, 5 = 409, 6 = 429, 7 = timeout.

## Trigger ids (cc-* triggers)

The plugin hooks resolve the cc-* triggers (11, plus cc-file-write when the `watch_paths` option is set) themselves (by slug, then exact name, else creation) and cache the ids in `$XDG_CACHE_HOME/ostrakon/triggers-<hash>.json` (default `~/.cache/ostrakon/`), see the plugin README. To read stats you need an id: take it from the list, by slug or by name.

```bash
ostra triggers list -o json | jq -r '.data[] | select(.slug == "cc-skill-use" or .name == "cc-skill-use") | .id'
```

Optionally configure aliases once so `events send` and `events stream` accept slugs:

```bash
ostra config set alias.cc-skill-use <uuid>      # one per trigger, from the list above
ostra config list        # aliases are listed last
```

Important: only `events send` and `events stream` resolve aliases. `events list` and `events stats` take a trigger UUID (`<trigger-id>`), so resolve the alias first:

```bash
id=$(ostra config get alias.cc-skill-use)
ostra events stats "$id" --from now-7d --interval 1d -o json | jq '{total: .data.total, buckets: .data.buckets}'
ostra events stream cc-skill-use --json      # alias accepted here
```

## Common read recipes

```bash
ostra triggers list -o json | jq -r '.data[] | [.id,.name] | @tsv'
ostra triggers metadata "$id"                                   # metadata keys seen on a trigger
ostra events list "$id" --from now-1h --limit 20 --sort desc -o json
ostra events list "$id" --from now-24h --filter '{"domain":"project:myrepo"}' -o json
ostra events stats "$id" --from now-30d --interval 1d --filter '{"skill":"ostra"}'
ostra groups list ; ostra groups stats <group-id> --from now-7d --interval 1h
ostra account usage
```

- Times: relative (`now-1h`, `now-7d`) or RFC3339. `--cursor <next>` continues a list when `has_more` is true. A bare date (`2026-10-23`) is rejected by `--from`/`--to`: use `2026-10-23T00:00:00Z`. JSON output is `-o json` (`--json` exists only on `events stream`). `events list` is capped by `--limit` (default page): paginate with `--cursor` until `has_more` is false. Without `--from`, `events list` only returns a recent window (often empty): pass an explicit old bound (e.g. `2020-01-01T00:00:00Z`) to reach the first event. `--limit 1000` is honored.
- `--filter` takes a JSON object matched against event metadata. The hook metadata keys are: `source`, `trigger`, `host`, `user`, `cwd`, `tool`, `file`, `session`, `skill`, `domain` (plus `session_source`, `reason`, `agent_type`, `label` on some events). Run `triggers metadata` to confirm the keys before filtering.
- CSV output works only for tabular commands (`triggers list`, `events list|stats`, `groups list|triggers|stats`, `account usage`, `config list`, ...).
- Exit code 0 on Ctrl+C for `events stream`; it never ends by itself, so bound it (`timeout 30 ostra events stream ...`).

## Sending an event (only on explicit request)

```bash
ostra events send cc-skill-use --meta source=manual --meta-str note="user requested"
ostra events send cc-skill-use --hook --meta-str skill=ostra     # fire-and-forget, always exit 0, failures in the default fail log (see `ostra events send --help`)
ostra events send <alias> --batch events.json                   # {"events":[{"metadata":{...}}]}
```

`--meta k=v` types JSON-valid values (number, bool); `--meta-str` forces a string; `--meta-json '{...}'` or `-` for stdin. Do not put secrets, prompts or command arguments in metadata. The plugin hooks already send these triggers automatically, so manual sends pollute the stats: say so to the user before running one.
