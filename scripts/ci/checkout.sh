#!/usr/bin/env bash
set -eu

# Reuse one Zig build cache across runs instead of the per-checkout
# .zig-cache. Entries are content-addressed, so concurrent jobs and different
# commits share it safely. Reclaim caches past a size cap or when free disk
# space on the shared runner drops below the safety floor.
cache="$HOME/ci/zig-cache"
cache_cap_kib=$((20 * 1024 * 1024))
min_free_kib=$((15 * 1024 * 1024))
emergency_free_kib=$((1 * 1024 * 1024))
[ -d "$HOME/ci" ] || mkdir -p "$HOME/ci"

clear_zig_cache_artifacts() {
  local dir=$1
  # Remove manifests (h/, z/, c/) together with objects (o/) so Zig never sees
  # an orphaned manifest referencing a deleted archive; keep p/ (fetched pkgs).
  rm -rf "$dir/c" "$dir/h" "$dir/o" "$dir/z" "$dir/tmp" 2>/dev/null || true
}

prune_lock="$HOME/ci/.cache-prune.lock"
find "$HOME/ci" -maxdepth 1 -type d -name '.cache-prune.lock' -mmin +10 -exec rmdir {} + 2>/dev/null || true
if mkdir "$prune_lock" 2>/dev/null; then
  trap 'rmdir "$prune_lock" 2>/dev/null || true' EXIT
  avail_kib=$(df -Pk "$HOME/ci" | awk 'NR==2 {print $4}')
  if [ "${avail_kib:-0}" -lt "$emergency_free_kib" ]; then
    echo "CI disk guard: emergency free=${avail_kib}KiB; clearing Zig/Cargo build caches" >&2
    clear_zig_cache_artifacts "$cache"
    clear_zig_cache_artifacts "$HOME/.cache/zig"
    rm -rf "$cache".stale.* "$HOME/ci/cargo-target" 2>/dev/null || true
  fi
  [ -d "$cache" ] || mkdir -p "$cache"
  cache_marker="$HOME/ci/.zig-cache-v2"
  if [ ! -f "$cache_marker" ] && ! pgrep -x zig >/dev/null 2>&1; then
    echo "CI disk guard: resetting Zig build caches to clear any orphaned manifests" >&2
    clear_zig_cache_artifacts "$cache"
    clear_zig_cache_artifacts "$HOME/.cache/zig"
    touch "$cache_marker"
  fi
  if [ -d "$HOME/ci/work" ]; then
    find "$HOME/ci/work" -maxdepth 3 -type d \( -name 'reirin.*' -o -name 'reirin-tests.*' \) -mmin +120 -exec rm -rf {} + 2>/dev/null || true
  fi
  rm -rf "$cache".stale.* 2>/dev/null || true
  avail_kib=$(df -Pk "$HOME/ci" | awk 'NR==2 {print $4}')
  cache_kib=$(du -sk "$cache" | awk '{print $1}')
  if [ "$cache_kib" -gt "$cache_cap_kib" ] || [ "$avail_kib" -lt "$min_free_kib" ]; then
    if ! pgrep -x zig >/dev/null 2>&1; then
      echo "CI disk guard: free=${avail_kib}KiB zig-cache=${cache_kib}KiB; pruning Zig cache" >&2
      stale="$cache.stale.$$"
      if mv "$cache" "$stale" 2>/dev/null; then
        mkdir -p "$cache"
        rm -rf "$stale"
      else
        rm -rf "$cache" && mkdir -p "$cache"
      fi
    fi
    avail_kib=$(df -Pk "$HOME/ci" | awk 'NR==2 {print $4}')
    if [ "$avail_kib" -lt "$min_free_kib" ]; then
      if ! pgrep -x zig >/dev/null 2>&1; then
        echo "CI disk guard: free=${avail_kib}KiB still low; pruning global Zig cache artifacts" >&2
        clear_zig_cache_artifacts "$HOME/.cache/zig"
      fi
      if ! pgrep -x cargo >/dev/null 2>&1 && ! pgrep -x rustc >/dev/null 2>&1; then
        echo "CI disk guard: free=${avail_kib}KiB still low; pruning cargo-target" >&2
        rm -rf "$HOME/ci/cargo-target" 2>/dev/null || true
      fi
    fi
    avail_after_kib=$(df -Pk "$HOME/ci" | awk 'NR==2 {print $4}')
    echo "CI disk guard: free after prune=${avail_after_kib}KiB" >&2
  fi
  rmdir "$prune_lock" 2>/dev/null || true
  trap - EXIT
else
  waited=0
  while [ -d "$prune_lock" ] && [ "$waited" -lt 15 ]; do
    sleep 1
    waited=$((waited + 1))
  done
fi
[ -d "$cache" ] || mkdir -p "$cache"

checkout=$(mktemp -d "$RUNNER_TEMP/reirin.XXXXXX")
printf 'CI_CHECKOUT=%s\n' "$checkout" >> "$GITHUB_ENV"
printf 'ZIG_LOCAL_CACHE_DIR=%s\n' "$cache" >> "$GITHUB_ENV"
auth=$(printf 'x-access-token:%s' "$GITEA_TOKEN" | base64 | tr -d '\n')

git_retry() {
  local attempt=1
  while true; do
    if "$@"; then
      return 0
    fi
    if [ "$attempt" -ge 4 ]; then
      return 1
    fi
    echo "CI checkout: git command failed (attempt $attempt/4); retrying..." >&2
    sleep $((attempt * 2))
    attempt=$((attempt + 1))
  done
}

clone_repo() {
  rm -rf "$checkout"
  mkdir -p "$checkout"
  git -c http.extraheader="Authorization: Basic $auth" clone --no-checkout --no-tags "$GITEA_SERVER_URL/$GITEA_REPOSITORY.git" "$checkout"
}

git_retry clone_repo
base=${PUSH_BEFORE:-}
if [ "$EVENT_NAME" = pull_request ]; then
  EVENT_SHA=$PR_SHA
  base=${PR_BASE:-}
elif [ "${PUSH_DELETED:-}" = true ]; then
  EVENT_SHA=refs/heads/main
fi
git_retry git -C "$checkout" -c http.extraheader="Authorization: Basic $auth" fetch origin "$EVENT_SHA"
git -C "$checkout" checkout --detach FETCH_HEAD
if [ -n "$base" ] && [ "$base" != 0000000000000000000000000000000000000000 ]; then
  git_retry git -C "$checkout" -c http.extraheader="Authorization: Basic $auth" fetch origin "$base"
fi
