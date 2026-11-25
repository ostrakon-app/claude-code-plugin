# Contributing to the Ostrakon Claude Code plugin

Issues and pull requests are welcome. For anything beyond a small fix, open an issue first.

## Setup

You need Claude Code, `bash`, `jq` and `curl`. The tests use GNU `date -d`.

Load the plugin from a local checkout for one session:

```
claude --plugin-dir /path/to/claude-code-plugin
```

Or add the checkout as a marketplace and install from it:

```
/plugin marketplace add /path/to/claude-code-plugin
/plugin install ostrakon@ostrakon-app
```

After an edit, run `/reload-plugins` in the session. Set `api_url` and `api_key` with
`/plugin configure ostrakon`, or leave them unset: the hooks then do nothing.

## Checks

Run all of these before a pull request:

```
for f in $(git ls-files '*.sh'); do bash -n "$f"; done
for f in $(git ls-files '*.json'); do jq empty "$f"; done
bash tests/run.sh
```

`claude plugin validate .` checks the plugin and marketplace manifests when your Claude Code has it.
The tests need no network and no Ostrakon account. If you change behaviour the tests do not cover,
say how you tried it in the pull request.

## Conventions

- Do not commit API keys, tokens or an OSP, not even in examples.
- Update the README when behaviour visible to users changes.
- Do not describe a feature in the docs before it works.
- Hooks must always exit 0 and never block a turn.
- The API key never goes in a command line.

## Commits

[Conventional Commits](https://www.conventionalcommits.org/).

```
<type>[(scope)][!]: <subject>

[body]
```

- Types: `feat` `fix` `perf` `refactor` `doc` `test` `ci` `build` `chore`
- Scopes (optional): `hooks` `skills` `tests` `root`
- Subject: 72 characters at most, English, imperative mood
- Body wrapped at 100 characters
- Breaking change: `!` before the colon

No AI attribution trailer in commits: no `Co-Authored-By` line for a tool, no "generated with"
footer. Use whatever tools you like, you answer for what you submit.

## Licence

Contributions are accepted under the [MIT licence](./LICENSE) of the repo.

Conduct: [Code of Conduct](https://github.com/ostrakon-app/.github/blob/main/CODE_OF_CONDUCT.md). Security issues: [SECURITY.md](./SECURITY.md).
