# Changelog

## 0.7.0

- BREAKING (default changed): full paths are no longer sent by default. The default `detail = minimal` sends `cwd` as the git root folder name and `file` as the file name. Set `detail = full` to keep the previous behavior (full paths, 200 chars max), so existing views that group by path keep working.
- New options: `detail` (`minimal`, `paths`, `full`), and per-field overrides `cwd` and `file` (`none`, `name`, `relative`, `full`), `host` and `user` (`on`, `off`). A field set to `none` or `off` is absent from the metadata.
- An invalid value is reported at SessionStart and falls back to minimal.
- `domain_rules`, `project:<repo>` and `watch_paths` are still computed on the full local path before any reduction.
