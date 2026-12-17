#!/usr/bin/env bash
# Advance notes to origin/main: mirror-clone, stage the app, guard the candidate
# in a scratch container, swap current, restart the pro container, and prune old
# Builds.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)

NOTES_ROOT=${NOTES_ROOT:-/srv/rpi/pro/notes-app}
NOTES_DATA=${NOTES_DATA:-/srv/rpi/pro/notes}
NOTES_REPO=${NOTES_REPO:-https://github.com/vieitesss/notes.git}
NOTES_BRANCH=${NOTES_BRANCH:-main}
NOTES_KEEP=${NOTES_KEEP:-3}
NOTES_PORT=${NOTES_PORT:-9080}
NOTES_IMAGE=${NOTES_IMAGE:-node:22-alpine}

PROBE_PORT=4398

dry_run=0
prune_only=0
notified=0
probe_name=""
stage_dir=""

usage() {
  cat <<'EOF'
usage: notes-build.sh [--dry-run] [--prune-only] [--help]

  --dry-run     Stage and guard the candidate, but do not swap or prune.
  --prune-only  Prune old Builds under $NOTES_ROOT/dist and exit.
  --help        Show this message and exit.
EOF
}

notify() {
  "$here/notify.sh" "notes-build: $*" 2>/dev/null || true
}

die() {
  echo "notes-build: $*" >&2
  notified=1
  notify "FAILED: $*"
  exit 1
}

cleanup() {
  if [[ -n "$probe_name" ]]; then
    docker rm -f "$probe_name" >/dev/null 2>&1 || true
    probe_name=""
  fi
  if [[ -n "$stage_dir" && -d "$stage_dir" ]]; then
    rm -rf -- "$stage_dir"
    stage_dir=""
  fi
}

on_err() {
  local line=$1
  if ((notified == 0)); then
    echo "notes-build: failed at line $line" >&2
    notified=1
    notify "FAILED at line $line"
  fi
}

trap cleanup EXIT
trap 'on_err $LINENO' ERR

while (($#)); do
  case $1 in
    --dry-run) dry_run=1 ;;
    --prune-only) prune_only=1 ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

health_matches() {
  local port=$1 expected_sha=$2
  local body
  body=$(curl -fsS --connect-timeout 2 --max-time 3 "http://127.0.0.1:${port}/health" 2>/dev/null) || return 1
  grep -Eq "\"build\"[[:space:]]*:[[:space:]]*\"${expected_sha}\"" <<<"$body"
}

wait_for_health() {
  local port=$1 expected_sha=$2 attempts=${3:-30}
  local i
  for i in $(seq "$attempts"); do
    if health_matches "$port" "$expected_sha"; then
      return 0
    fi
    if ((i < attempts)); then
      sleep 1
    fi
  done
  return 1
}

prune_builds() {
  [[ "$NOTES_KEEP" =~ ^[0-9]+$ ]] \
    || die "invalid NOTES_KEEP: $NOTES_KEEP (must be a non-negative integer)"

  local dist_dir="$NOTES_ROOT/dist"
  [[ -d "$dist_dir" ]] || return 0

  local current_target=""
  if [[ -L "$dist_dir/current" ]]; then
    current_target=$(basename "$(readlink -f "$dist_dir/current")")
  fi

  local -a dirs=()
  mapfile -t dirs < <(
    find "$dist_dir" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%T@ %f\n' \
      | sort -rn \
      | awk '{print $2}'
  )

  local i=0 name
  for name in "${dirs[@]}"; do
    i=$((i + 1))
    if ((i <= 10#$NOTES_KEEP)) || [[ -n "$current_target" && "$name" == "$current_target" ]]; then
      continue
    fi
    if ((dry_run)); then
      echo "notes-build: dry-run: would prune $name"
    else
      echo "notes-build: pruning $name"
      rm -rf -- "$dist_dir/$name"
    fi
  done

  local -a stage_dirs=()
  mapfile -t stage_dirs < <(
    find "$dist_dir" -mindepth 1 -maxdepth 1 -type d -name '.*.tmp.*' -printf '%f\n'
  )

  local stage pid
  for stage in "${stage_dirs[@]}"; do
    pid=${stage##*.tmp.}
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    if kill -0 "$pid" 2>/dev/null; then
      continue
    fi
    if ((dry_run)); then
      echo "notes-build: dry-run: would prune stale stage dir $stage"
    else
      echo "notes-build: pruning stale stage dir $stage"
      rm -rf -- "$dist_dir/$stage"
    fi
  done
}

if ((prune_only)); then
  prune_builds
  exit 0
fi

# 1. Probe the live container before anything else; warn and continue if down.
if ! curl -fsS --connect-timeout 2 --max-time 3 "http://127.0.0.1:${NOTES_PORT}/health" >/dev/null 2>&1; then
  echo "notes-build: warning: live container unhealthy on 127.0.0.1:${NOTES_PORT}" >&2
  notify "live container unhealthy on 127.0.0.1:${NOTES_PORT}"
fi

# 2. Mirror clone / advance to origin/$NOTES_BRANCH.
src="$NOTES_ROOT/src"
dist_root="$NOTES_ROOT/dist"
mkdir -p "$dist_root"

if [[ ! -d "$src/.git" ]]; then
  git clone --depth 1 --branch "$NOTES_BRANCH" "$NOTES_REPO" "$src"
else
  git -C "$src" fetch --depth 1 origin "$NOTES_BRANCH"
  git -C "$src" reset --hard FETCH_HEAD
fi

sha=$(git -C "$src" rev-parse --short HEAD)
build="$dist_root/$sha"

if [[ -d "$build" ]]; then
  echo "notes-build: $sha already staged, reconciling"
else
  # 3. Stage the app into a temporary directory before guarding.
  stage_dir="$dist_root/.${sha}.tmp.$$"
  mkdir -p "$stage_dir"
  cp -a "$src/package.json" "$src/src" "$src/public" "$stage_dir/"
  printf '%s\n' "$sha" > "$stage_dir/BUILD"

  # 4. Guard: boot candidate on a scratch port and verify health + notes API.
  probe_name="notes-probe-$$"
  docker run --rm -d \
    --name "$probe_name" \
    -p "127.0.0.1:${PROBE_PORT}:3000" \
    -e PORT=3000 \
    -e DATA_DIR=/data \
    -v "$stage_dir":/app:ro \
    -v "$NOTES_DATA":/data:ro \
    "$NOTES_IMAGE" \
    node /app/src/server.js >/dev/null

  wait_for_health "$PROBE_PORT" "$sha" \
    || die "guard failed: /health did not report build $sha within 30s"

  curl -fsS --connect-timeout 2 --max-time 3 "http://127.0.0.1:${PROBE_PORT}/api/notes" >/dev/null \
    || die "guard failed: GET /api/notes did not return 200"

  docker rm -f "$probe_name" >/dev/null 2>&1 || true
  probe_name=""

  mv "$stage_dir" "$build"
  stage_dir=""
fi

if ((dry_run)); then
  echo "notes-build: dry-run passed for $sha (no swap, no prune)"
  exit 0
fi

# 5. Query containers, atomically swap current, and reconcile the pro container.
ps_out=$(
  docker ps -q \
    --filter label=com.docker.compose.project=rpi-pro \
    --filter label=com.docker.compose.service=notes
) || die "docker ps failed"

containers=()
if [[ -n "$ps_out" ]]; then
  mapfile -t containers <<<"$ps_out"
fi

((${#containers[@]} <= 1)) || die "expected 1 notes container, found ${#containers[@]}"

ln -sfn "$sha" "$dist_root/.current.new"
mv -Tf "$dist_root/.current.new" "$dist_root/current"

if ((${#containers[@]} == 0)); then
  prune_builds
  echo "notes-build: current -> $sha; notes container not deployed yet, skipping restart"
  exit 0
fi

if ! wait_for_health "$NOTES_PORT" "$sha" 4; then
  docker restart "${containers[0]}" >/dev/null

  wait_for_health "$NOTES_PORT" "$sha" \
    || die "post-swap health check failed: live container did not report build $sha within 30s"
fi

# 6. Prune old Builds after a successful swap.
prune_builds
echo "notes-build: live on $sha"
