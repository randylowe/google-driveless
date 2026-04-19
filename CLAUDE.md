# CLAUDE.md

Project-specific guidance for working on google-driveless.

## Platform

macOS only. `fswatch` is macOS-specific and some path assumptions (e.g. `~/Library/Caches/rclone/`) are macOS-specific. Linux support is not yet implemented — do not add Linux-specific code without flagging it clearly.

## Bash compatibility

The script must remain compatible with **bash 3.2**, which is the version shipped with macOS. Do not use:

- `mapfile` / `readarray` — use `while IFS= read -r line; do ...; done < <(...)` instead
- `declare -A` (associative arrays)
- Any other bash 4+ features

## `set -euo pipefail` interactions

The script uses strict mode. Two failure patterns to watch for:

1. **Functions that end with a falsy expression** — the last line of a function becomes its return code. If it evaluates to false (e.g. `[[ "$VAR" = true ]] && array+=(--flag)` when VAR is false), `set -e` will treat the function as failed. Always end non-trivial functions with an explicit `return 0`.

2. **`do_sync` calls inside watch loops** — any sync failure inside the `fswatch | while read` loop will kill the loop unless guarded. Always call as `do_sync ... || true`.

## Config file

- `google-driveless.yaml` — personal config, **gitignored**, never commit it
- `google-driveless.yaml.example` — committed to the repo, contains placeholder paths only

## Filters

Filters are defined inline in the YAML config under `defaults.filters` (applies to all profiles) and `profiles[].filters` (per-profile, merged on top). There is no separate filter file. The `filter_from:` key does not exist — do not reintroduce it.

## Dependencies

- **yq** must be v4 (go-based). v3 uses different syntax and will silently produce wrong output. The script checks for yq but does not validate the version.
- **rclone**, **fswatch** — installed via Homebrew. The `ensure_dep` function handles prompting if missing.

## Key functions

| Function | Purpose |
|---|---|
| `run_rclone` | Shared rclone runner — handles stale lock auto-recovery and missing baseline auto-resync |
| `do_sync` | Wraps `run_rclone` with a local lock file to prevent concurrent syncs |
| `build_args` | Assembles the rclone argument array from config; must end with `return 0` |
| `build_filter_file` | Merges defaults + profile filters into a temp file for `--filter-from` |
| `load_profile` | Reads a profile from YAML into globals using yq |
