#!/usr/bin/env bash
# macOS only. Linux support is not yet implemented.
set -euo pipefail

# ---------------------------------------------------------------------------
# google-driveless.sh — multi-profile bidirectional Google Drive sync
#
# Profiles are defined in google-driveless.yaml (next to this script).
# Each profile specifies its own local/remote paths and can override defaults.
#
# Usage:
#   ./google-driveless.sh                          # sync all profiles
#   ./google-driveless.sh --profile lionrock       # sync one profile
#   ./google-driveless.sh --watch                  # watch all profiles
#   ./google-driveless.sh --watch --profile work   # watch one profile
#   ./google-driveless.sh --dry-run                # preview only
#   ./google-driveless.sh --config my.yaml         # alternate config
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Bidirectionally syncs folders with rclone remotes using profiles from a YAML config.

Profile selection:
  --profile NAME            Run a specific profile (default: all profiles)
  --config FILE             Path to YAML config (default: google-driveless.yaml next to script)
  --list                    List available profiles and exit

Sync options:
  --init                    First-time setup: establishes the sync baseline (required before first use)
  --resync                  Force a full resync (alias for --init)
  --dry-run                 Preview changes only, do not sync

Watch mode:
  -w, --watch               Monitor local folders and poll remotes continuously
                            Multiple profiles run as parallel watchers.

Per-run overrides (take precedence over YAML config values):
  --bwlimit LIMIT           Bandwidth limit (e.g. 10M)
  --transfers N             Parallel transfers
  --checkers N              Parallel checkers
  --retries N               Retries on failure
  --tpslimit N              Transactions per second limit
  --debounce SECS           Seconds after last local change before syncing
  --poll-interval SECS      Seconds between remote polls (watch mode)
  --no-gdocs                Skip Google Docs files
  --no-progress             Disable progress display
  --no-verbose              Disable verbose (-vv) output
  --no-resilient            Disable --resilient mode

  -h, --help                Show this help message
EOF
}

# ---------------------------------------------------------------------------
# Dependency check
# ---------------------------------------------------------------------------
ensure_dep() {
  local cmd=$1 pkg=${2:-$1}
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[$cmd] not found. Installing via brew..."
    if ! command -v brew >/dev/null 2>&1; then
      echo "Homebrew is required but not installed. Visit https://brew.sh to install it."
      exit 1
    fi
    brew install "$pkg"
  fi
}

ensure_dep rclone
ensure_dep yq

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
CONFIG_FILE="${SCRIPT_DIR}/google-driveless.yaml"
PROFILE_NAME=""
WATCH_MODE=false
RESYNC=false
DRY_RUN=false
LIST_PROFILES=false

# CLI overrides — empty means "use YAML value"
CLI_BWLIMIT=""
CLI_TRANSFERS=""
CLI_CHECKERS=""
CLI_RETRIES=""
CLI_TPSLIMIT=""
CLI_DEBOUNCE=""
CLI_POLL_INTERVAL=""
CLI_NO_GDOCS=""
CLI_NO_PROGRESS=""
CLI_NO_VERBOSE=""
CLI_NO_RESILIENT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)          usage; exit 0 ;;
    --list)             LIST_PROFILES=true; shift ;;
    --config)           CONFIG_FILE="$2"; shift 2 ;;
    --profile)          PROFILE_NAME="$2"; shift 2 ;;
    -w|--watch)         WATCH_MODE=true; shift ;;
    --init|--resync)    RESYNC=true; shift ;;
    --dry-run)          DRY_RUN=true; shift ;;
    --bwlimit)          CLI_BWLIMIT="$2"; shift 2 ;;
    --transfers)        CLI_TRANSFERS="$2"; shift 2 ;;
    --checkers)         CLI_CHECKERS="$2"; shift 2 ;;
    --retries)          CLI_RETRIES="$2"; shift 2 ;;
    --tpslimit)         CLI_TPSLIMIT="$2"; shift 2 ;;
    --debounce)         CLI_DEBOUNCE="$2"; shift 2 ;;
    --poll-interval)    CLI_POLL_INTERVAL="$2"; shift 2 ;;
    --no-gdocs)         CLI_NO_GDOCS=true; shift ;;
    --no-progress)      CLI_NO_PROGRESS=true; shift ;;
    --no-verbose)       CLI_NO_VERBOSE=true; shift ;;
    --no-resilient)     CLI_NO_RESILIENT=true; shift ;;
    --)                 shift; break ;;
    -*)                 echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    *)                  echo "Unexpected argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "Error: config file not found: $CONFIG_FILE" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Config loading (YAML via yq)
# ---------------------------------------------------------------------------

# Read a value from YAML: profile field overrides defaults.
# Usage: _cfg <yaml_key> [profile_name]
_cfg() {
  local key="$1" pname="${2:-}" val="null"

  if [[ -n "$pname" ]]; then
    val=$(yq ".profiles[] | select(.name == \"$pname\") | .$key" "$CONFIG_FILE" 2>/dev/null || echo "null")
  fi

  if [[ "$val" == "null" || -z "$val" ]]; then
    val=$(yq ".defaults.$key" "$CONFIG_FILE" 2>/dev/null || echo "null")
  fi

  if [[ "$val" == "null" ]]; then
    echo ""
  else
    echo "${val/#\~/$HOME}"   # expand leading ~
  fi
}

# Load all settings for a named profile into global vars.
load_profile() {
  local pname="$1"

  LOCAL_PATH=$(_cfg local "$pname")
  REMOTE_PATH=$(_cfg remote "$pname")
  build_filter_file "$pname"

  TRANSFERS=$(_cfg transfers "$pname")
  CHECKERS=$(_cfg checkers "$pname")
  MULTI_THREAD_STREAMS=$(_cfg multi_thread_streams "$pname")
  BWLIMIT=$(_cfg bwlimit "$pname")
  RETRIES=$(_cfg retries "$pname")
  LOW_LEVEL_RETRIES=$(_cfg low_level_retries "$pname")
  CONTIMEOUT=$(_cfg contimeout "$pname")
  TIMEOUT=$(_cfg timeout "$pname")
  TPSLIMIT=$(_cfg tpslimit "$pname")
  TPSLIMIT_BURST=$(_cfg tpslimit_burst "$pname")
  DRIVE_PACER_MIN_SLEEP=$(_cfg drive_pacer_min_sleep "$pname")
  DRIVE_PACER_BURST=$(_cfg drive_pacer_burst "$pname")

  DRIVE_SKIP_GDOCS=$(_cfg skip_gdocs "$pname")
  CREATE_EMPTY_SRC_DIRS=$(_cfg create_empty_src_dirs "$pname")
  TRACK_RENAMES=$(_cfg track_renames "$pname")
  SHOW_PROGRESS=$(_cfg show_progress "$pname")
  VERBOSE=$(_cfg verbose "$pname")
  RESILIENT=$(_cfg resilient "$pname")

  CONFLICT_RESOLVE=$(_cfg conflict_resolve "$pname")
  CONFLICT_LOSER=$(_cfg conflict_loser "$pname")
  CONFLICT_SUFFIX=$(_cfg conflict_suffix "$pname")

  WATCH_DEBOUNCE=$(_cfg debounce "$pname")
  REMOTE_POLL_INTERVAL=$(_cfg poll_interval "$pname")

  # CLI overrides take final precedence
  [[ -n "$CLI_BWLIMIT" ]]       && BWLIMIT="$CLI_BWLIMIT"
  [[ -n "$CLI_TRANSFERS" ]]     && TRANSFERS="$CLI_TRANSFERS"
  [[ -n "$CLI_CHECKERS" ]]      && CHECKERS="$CLI_CHECKERS"
  [[ -n "$CLI_RETRIES" ]]       && RETRIES="$CLI_RETRIES"
  [[ -n "$CLI_TPSLIMIT" ]]      && TPSLIMIT="$CLI_TPSLIMIT"
  [[ -n "$CLI_DEBOUNCE" ]]      && WATCH_DEBOUNCE="$CLI_DEBOUNCE"
  [[ -n "$CLI_POLL_INTERVAL" ]] && REMOTE_POLL_INTERVAL="$CLI_POLL_INTERVAL"
  [[ -n "$CLI_NO_GDOCS" ]]      && DRIVE_SKIP_GDOCS=false
  [[ -n "$CLI_NO_PROGRESS" ]]   && SHOW_PROGRESS=false
  [[ -n "$CLI_NO_VERBOSE" ]]    && VERBOSE=false
  [[ -n "$CLI_NO_RESILIENT" ]]  && RESILIENT=false

  SYNC_LOCK="/tmp/rclone-bisync-${pname}.lock"
}

# Merge defaults.filters + profile.filters into a temp file for rclone.
# Sets global FILTERS_FILE (empty string if no filters defined).
build_filter_file() {
  local pname="$1"
  local default_filters profile_filters all_filters

  default_filters=$(yq '.defaults.filters // [] | .[]' "$CONFIG_FILE" 2>/dev/null || true)
  profile_filters=$(yq ".profiles[] | select(.name == \"$pname\") | .filters // [] | .[]" "$CONFIG_FILE" 2>/dev/null || true)

  all_filters="$default_filters"
  [[ -n "$profile_filters" ]] && all_filters="${all_filters}"$'\n'"$profile_filters"
  all_filters=$(printf '%s' "$all_filters" | grep -v '^[[:space:]]*$' || true)

  if [[ -z "$all_filters" ]]; then
    FILTERS_FILE=""
    return
  fi

  FILTERS_FILE=$(mktemp /tmp/rclone-filters-XXXXXX)
  printf '%s\n' "$all_filters" > "$FILTERS_FILE"
}

get_all_profiles() {
  yq '.profiles[].name' "$CONFIG_FILE"
}

require_profile() {
  local pname="$1"
  if ! get_all_profiles | grep -qx "$pname"; then
    echo "Error: profile '$pname' not found in $CONFIG_FILE" >&2
    echo "Available profiles:" >&2
    get_all_profiles | sed 's/^/  /' >&2
    exit 1
  fi
}

if [[ "$LIST_PROFILES" = true ]]; then
  echo "Profiles in $CONFIG_FILE:"
  get_all_profiles | sed 's/^/  /'
  exit 0
fi

[[ -n "$PROFILE_NAME" ]] && require_profile "$PROFILE_NAME"

# ---------------------------------------------------------------------------
# rclone arg builder (reads globals set by load_profile)
# ---------------------------------------------------------------------------
build_args() {
  BUILT_ARGS=(
    bisync
    "$LOCAL_PATH"
    "$REMOTE_PATH"
    --transfers             "$TRANSFERS"
    --checkers              "$CHECKERS"
    --multi-thread-streams  "$MULTI_THREAD_STREAMS"
    --bwlimit               "$BWLIMIT"
    --retries               "$RETRIES"
    --low-level-retries     "$LOW_LEVEL_RETRIES"
    --contimeout            "$CONTIMEOUT"
    --timeout               "$TIMEOUT"
    --conflict-resolve      "$CONFLICT_RESOLVE"
    --conflict-loser        "$CONFLICT_LOSER"
    --conflict-suffix       "$CONFLICT_SUFFIX"
    --tpslimit              "$TPSLIMIT"
    --tpslimit-burst        "$TPSLIMIT_BURST"
    --drive-pacer-min-sleep "$DRIVE_PACER_MIN_SLEEP"
    --drive-pacer-burst     "$DRIVE_PACER_BURST"
  )

  [[ -n "$FILTERS_FILE" ]]              && BUILT_ARGS+=(--filter-from "$FILTERS_FILE")
  [[ "$DRIVE_SKIP_GDOCS" = true ]]      && BUILT_ARGS+=(--drive-skip-gdocs)
  [[ "$CREATE_EMPTY_SRC_DIRS" = true ]] && BUILT_ARGS+=(--create-empty-src-dirs)
  [[ "$TRACK_RENAMES" = true ]]         && BUILT_ARGS+=(--track-renames)
  [[ "$SHOW_PROGRESS" = true ]]         && BUILT_ARGS+=(--progress)
  [[ "$VERBOSE" = true ]]               && BUILT_ARGS+=(-vv)
  [[ "$RESILIENT" = true ]]             && BUILT_ARGS+=(--resilient)
  [[ "$RESYNC" = true ]]                && BUILT_ARGS+=(--resync)
  return 0
}

# ---------------------------------------------------------------------------
# Sync / check helpers
# ---------------------------------------------------------------------------

# Run rclone with stale-lock detection and auto-recovery.
# On failure, checks if the error is a stale bisync lock. If so, and no other
# rclone bisync is actively running, clears the lock and retries once.
# Usage: run_rclone <label>  (reads global BUILT_ARGS)
run_rclone() {
  local label="$1"
  local output
  output=$(mktemp)

  if rclone "${BUILT_ARGS[@]}" 2>&1 | tee "$output"; then
    rm -f "$output"
    return 0
  fi

  local lock_path no_baseline=false
  lock_path=$(grep -o 'rclone deletefile "[^"]*"' "$output" | sed 's/rclone deletefile "//;s/"//')
  grep -q "without a prior bisync listing" "$output" && no_baseline=true
  rm -f "$output"

  if [[ -n "$lock_path" ]]; then
    if pgrep -f "rclone bisync" > /dev/null 2>&1; then
      echo "[$label] Another bisync is already running. Skipping."
      return 1
    else
      echo "[$label] Stale bisync lock found. Clearing and retrying..."
      rclone deletefile "$lock_path"
      rclone "${BUILT_ARGS[@]}" || { echo "[$label] Sync finished with errors after retry."; return 1; }
      return 0
    fi
  fi

  if [[ "$no_baseline" = true ]]; then
    echo "[$label] No sync baseline found. Running initial sync to establish baseline..."
    rclone "${BUILT_ARGS[@]}" --resync || { echo "[$label] Initial sync failed."; return 1; }
    return 0
  fi

  echo "[$label] Sync finished with errors (see output above)."
  return 1
}

do_sync() {
  local label="$1" reason="${2:-manual}"
  if [[ -f "$SYNC_LOCK" ]]; then
    echo "[$label] Sync already in progress, skipping ($reason)."
    return
  fi
  touch "$SYNC_LOCK"
  echo "[$label] $(date '+%Y-%m-%d %H:%M:%S') — syncing ($reason)..."
  build_args
  run_rclone "$label" || true
  rm -f "$SYNC_LOCK"
  echo "[$label] Done."
}

check_remote() {
  local check_args=(check "$LOCAL_PATH" "$REMOTE_PATH" --quiet)
  [[ -n "$FILTERS_FILE" ]]         && check_args+=(--filter-from "$FILTERS_FILE")
  [[ "$DRIVE_SKIP_GDOCS" = true ]] && check_args+=(--drive-skip-gdocs)
  rclone "${check_args[@]}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Single-profile: one-shot sync (default / dry-run mode)
# ---------------------------------------------------------------------------
run_profile_once() {
  local pname="$1"
  load_profile "$pname"

  if [[ ! -d "$LOCAL_PATH" ]]; then
    echo "[$pname] Error: local path does not exist: $LOCAL_PATH" >&2
    return 1
  fi

  echo "[$pname] Local:  $LOCAL_PATH"
  echo "[$pname] Remote: $REMOTE_PATH"

  build_args
  local preview_args=("${BUILT_ARGS[@]}" --dry-run)
  local preview_log
  preview_log=$(mktemp)
  trap 'rm -f "$preview_log" "$FILTERS_FILE"' RETURN

  echo "[$pname] Previewing changes..."
  rclone "${preview_args[@]}" 2>&1 | tee "$preview_log"

  if ! grep -qiE "(new|changed|deleted|renamed|conflict)" "$preview_log"; then
    echo "[$pname] No changes detected."
    return 0
  fi

  if [[ "$DRY_RUN" = true ]]; then
    echo "[$pname] Dry-run: skipping actual sync."
    return 0
  fi

  echo "[$pname] Changes found. Running sync..."
  build_args
  run_rclone "$pname"
}

# ---------------------------------------------------------------------------
# Single-profile: continuous watch (runs as its own background process)
# ---------------------------------------------------------------------------
run_profile_watch() {
  local pname="$1"
  load_profile "$pname"

  if [[ ! -d "$LOCAL_PATH" ]]; then
    echo "[$pname/watch] Error: local path does not exist: $LOCAL_PATH" >&2
    exit 1
  fi

  ensure_dep fswatch

  local POLL_PID=""
  _cleanup() { [[ -n "$POLL_PID" ]] && kill "$POLL_PID" 2>/dev/null; rm -f "$SYNC_LOCK" "$FILTERS_FILE"; }
  trap _cleanup EXIT

  # Remote poller runs in background within this subshell
  (
    while true; do
      sleep "$REMOTE_POLL_INTERVAL"
      echo "[$pname/watch] Polling remote..."
      if ! check_remote; then
        echo "[$pname/watch] Remote changes detected."
        do_sync "$pname/watch" "remote change"
      else
        echo "[$pname/watch] Remote is in sync."
      fi
    done
  ) &
  POLL_PID=$!

  echo "[$pname/watch] Local:  $LOCAL_PATH"
  echo "[$pname/watch] Remote: $REMOTE_PATH"
  echo "[$pname/watch] Debounce: ${WATCH_DEBOUNCE}s | Remote poll: every ${REMOTE_POLL_INTERVAL}s"

  fswatch -ro -l "$WATCH_DEBOUNCE" "$LOCAL_PATH" | while read -r; do
    do_sync "$pname/watch" "local change" || true
  done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
ALL_PROFILES=()
while IFS= read -r line; do ALL_PROFILES+=("$line"); done < <(get_all_profiles)
PROFILES=("${ALL_PROFILES[@]}")
[[ -n "$PROFILE_NAME" ]] && PROFILES=("$PROFILE_NAME")

if [[ "$WATCH_MODE" = true ]]; then
  WATCH_PIDS=()

  for pname in "${PROFILES[@]}"; do
    run_profile_watch "$pname" &
    WATCH_PIDS+=($!)
  done

  trap 'echo; echo "[watch] Stopping all watchers..."; kill "${WATCH_PIDS[@]}" 2>/dev/null; exit 0' INT TERM

  echo
  echo "[watch] Watching ${#PROFILES[@]} profile(s). Press Ctrl+C to stop."
  wait "${WATCH_PIDS[@]}"
  exit 0
fi

# Default / dry-run: run profiles sequentially
EXIT_CODE=0
for pname in "${PROFILES[@]}"; do
  echo
  run_profile_once "$pname" || EXIT_CODE=$?
done
exit $EXIT_CODE
