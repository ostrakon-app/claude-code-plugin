## What and why

<!-- The problem, then the change. Link the issue: Fixes #n -->

## Checks

- [ ] `bash -n` on the scripts, `jq empty` on the JSON files and `bash tests/run.sh` pass
- [ ] Tried in a real Claude Code session (`claude --plugin-dir <path>`) when the change touches a hook
- [ ] README updated when behaviour visible to users changed
- [ ] Commits follow Conventional Commits, no AI attribution trailer
