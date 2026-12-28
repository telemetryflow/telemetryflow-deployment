#!/usr/bin/env bash
# ===========================================================================
# run-container.sh
# Build, tag, and/or push TelemetryFlow Operator Docker images.
#
# TelemetryFlow Operator - TelemetryFlow Observability
# AI-Powered Observability & Incident Response Management (IRM) Platform
# Copyright (c) 2024-2026 Telemetri Data Indonesia. All rights reserved.
#
# Usage:
#   ./run-container.sh [options]
#
# Options:
#   -b, --build           Build the Operator image
#   -t, --tag <version>   Override version tag (default: 1.5.0)
#   -sha, --sha <hash>    Build from a specific git commit (short or full hash,
#                         tag, or anything rev-parse accepts) using a temporary
#                         detached worktree — the current working tree and the
#                         ongoing development on this branch are NEVER touched.
#                         Only :<version>-<commit> and :<commit> tags are
#                         produced; :latest / :<version> / :demo-* stay on the
#                         current build.
#   -p, --push            Push tags to registry
#   -c, --complete        Complete: build, tag, and push
#   -n, --no-cache        Build without Docker cache
#   --profile <name>      Start with docker-compose profile (core, monitoring, all, tools)
#   --up                  Start containers (docker-compose up)
#   --down                Stop containers (docker-compose down)
#   -h, --help            Show help
#
# Examples:
#   ./run-container.sh                        # Build Operator, tag only
#   ./run-container.sh -b -t 2.1.0            # Build with custom tag
#   ./run-container.sh -c                     # Build, tag, push
#   ./run-container.sh -c -t 2.1.0            # Complete with custom tag
#   ./run-container.sh -b -n                  # Build without Docker cache
#   ./run-container.sh -sha abc1234 -b        # Rebuild a specific commit (worktree)
#   ./run-container.sh --up                   # Start Operator only
#   ./run-container.sh --up --profile core    # Start with core profile
#   ./run-container.sh --up --profile all     # Start full stack
#   ./run-container.sh --down                 # Stop all containers
#
# Images:
#   operator → telemetryflow/telemetryflow-operator
#
# Tags generated per image:
#   :latest, :<version>, :<version>-<commit>, :<commit>[-dirty], :demo-<YYYYMMDD>
# The bare :<commit> tag is the immutable per-build identity — it survives version
# bumps and never moves (dirty builds get :<commit>-dirty so the clean alias is
# never overwritten). The :<version> tag (e.g. 1.5.0) stays the release identity.
#
# With -sha <hash>, images are built from that commit inside a temporary detached
# git worktree: only :<version>-<commit> and :<commit> are tagged/pushed, so a
# historical rebuild can never clobber the current :latest / :<version> / :demo-*
# and never disturbs uncommitted work on the branch.
# ===========================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------
IMAGE_OPERATOR="telemetryflow/telemetryflow-operator"
VERSION="2.6.0"
COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
COMMIT_FULL=$(git rev-parse HEAD 2>/dev/null || echo "unknown")
GIT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "detached")
GIT_DIRTY=$(test -n "$(git status --porcelain 2>/dev/null)" && echo "-dirty" || echo "")
YYYYMMDD=$(date +"%Y%m%d")

# Immutable per-build identity: the bare short commit hash. A dirty working tree
# appends -dirty so the clean per-commit alias is never overwritten by a local
# dev build on the same branch.
HASH_TAG="${COMMIT}${GIT_DIRTY}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
header() { echo -e "\n$1\n----------------------------------------------------------"; }

# Print which git commit this build is producing (SHOWN in the build output).
show_build_commit() {
  echo ""
  echo "  ── Git provenance ─────────────────────────────────────"
  echo "     commit : ${COMMIT}${GIT_DIRTY}  (${COMMIT_FULL})"
  echo "     branch : ${GIT_BRANCH}"
  echo "     tag    : ${VERSION}-${COMMIT}"
  echo "     hash   : ${HASH_TAG}  (immutable per-build)"
  $IS_COMMIT_BUILD && echo "     mode   : specific-commit build (temporary worktree)"
  [ -n "${GIT_DIRTY}" ] && echo "     WARNING: working tree has uncommitted changes (-dirty)"
  echo "  ───────────────────────────────────────────────────────"
  echo ""
}

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  -b, --build            Build the Operator image
  -t, --tag <version>    Override version tag (default: ${VERSION})
  -sha, --sha <hash>    Build from a specific git commit via a temporary
                         worktree (current working tree untouched; only
                         :<version>-<commit> and :<commit> tags are produced)
  -p, --push             Push tags to registry
  -c, --complete         Complete: build, tag, and push
  -n, --no-cache         Build without Docker cache
  --profile <name>       Docker Compose profile (core, monitoring, all, tools)
  --up                   Start containers (docker-compose up)
  --down                 Stop containers (docker-compose down)
  -h, --help             Show this help

Examples:
  $0                        # Build Operator, tag only
  $0 -b -t 1.5.0            # Build with custom tag
  $0 -c                     # Build, tag, push
  $0 -b -n                  # Build without Docker cache
  $0 -sha abc1234 -b        # Rebuild a specific commit (worktree)
  $0 --up                   # Start Operator only
  $0 --up --profile core    # Start with core profile
  $0 --up --profile all     # Start full stack
  $0 --down                 # Stop all containers

Profiles:
  core        Backend + Frontend + Postgres + ClickHouse + Redis + NATS
  monitoring  TFO Collector + TFO Agent + Jaeger
  tools       Portainer
  all         Everything combined
EOF
  exit 0
}

# ---------------------------------------------------------------------------
# Specific-commit build (-sha) — temporary detached worktree
# ---------------------------------------------------------------------------
# Building an arbitrary historical commit must never disturb the current
# development flow: the main working tree (including uncommitted changes and
# build artifacts) stays exactly as it is. We materialize the target commit in
# a throw-away `git worktree add --detach`, build the operator subdir there, and
# remove it afterwards. The operator lives under operator/ in the deployment
# repo, so the build context inside the worktree is "<worktree>/operator".
ARG_SHA=""
IS_COMMIT_BUILD=false
BUILD_CTX="."
WORKTREE_DIR=""

setup_commit_vars() {
  local resolved
  resolved=$(git rev-parse --verify --quiet "${ARG_SHA}^{commit}") || {
    echo "Error: commit '${ARG_SHA}' not found in this repository."
    exit 1
  }
  IS_COMMIT_BUILD=true
  COMMIT_FULL="$resolved"
  COMMIT=$(git rev-parse --short "$COMMIT_FULL")
  GIT_BRANCH="detached@${COMMIT}"
  GIT_DIRTY=""        # a worktree checkout is always clean
  HASH_TAG="$COMMIT"  # immutable alias for the target commit
}

enter_worktree() {
  WORKTREE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tfo-operator-build-${COMMIT}-XXXXXX")
  git worktree add --detach "$WORKTREE_DIR" "$COMMIT_FULL"
  BUILD_CTX="$WORKTREE_DIR/operator"
  echo "  worktree: ${WORKTREE_DIR}  (@${COMMIT})"
  if [[ ! -f "$BUILD_CTX/Dockerfile" ]]; then
    echo "Error: operator/Dockerfile not found at commit ${COMMIT} — nothing to build."
    exit 1
  fi
}

cleanup_commit_build() {
  if [[ -n "$WORKTREE_DIR" && -d "$WORKTREE_DIR" ]]; then
    git worktree remove --force "$WORKTREE_DIR" || true
    git worktree prune || true
    echo "  worktree removed: ${WORKTREE_DIR}"
  fi
}
trap cleanup_commit_build EXIT

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
build_operator() {
  header "Building TelemetryFlow Operator..."
  show_build_commit
  local cache_args=()
  if $NO_CACHE; then
    cache_args+=(--no-cache)
  fi
  docker build \
    "${cache_args[@]}" \
    --build-arg VERSION="${VERSION}" \
    --build-arg GIT_COMMIT="${COMMIT}" \
    --build-arg GIT_BRANCH="${GIT_BRANCH}" \
    --build-arg BUILD_TIME="$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    -t "${IMAGE_OPERATOR}:latest" \
    "${BUILD_CTX}"
}

# ---------------------------------------------------------------------------
# Tag — in specific-commit mode only the immutable identity tags are created,
# so :latest / :<version> / :demo-* keep pointing at the current build.
# ---------------------------------------------------------------------------
tag_image() {
  header "Tagging Operator..."
  if $IS_COMMIT_BUILD; then
    docker tag "${IMAGE_OPERATOR}:latest" "${IMAGE_OPERATOR}:${VERSION}-${COMMIT}"
    docker tag "${IMAGE_OPERATOR}:latest" "${IMAGE_OPERATOR}:${HASH_TAG}"
    return 0
  fi
  docker tag "${IMAGE_OPERATOR}:latest" "${IMAGE_OPERATOR}:${VERSION}"
  docker tag "${IMAGE_OPERATOR}:latest" "${IMAGE_OPERATOR}:${VERSION}-${COMMIT}"
  docker tag "${IMAGE_OPERATOR}:latest" "${IMAGE_OPERATOR}:${HASH_TAG}"
  docker tag "${IMAGE_OPERATOR}:latest" "${IMAGE_OPERATOR}:demo-${YYYYMMDD}"
}

# ---------------------------------------------------------------------------
# Push
# ---------------------------------------------------------------------------
push_image() {
  header "Pushing Operator..."
  if $IS_COMMIT_BUILD; then
    docker push "${IMAGE_OPERATOR}:${VERSION}-${COMMIT}"
    docker push "${IMAGE_OPERATOR}:${HASH_TAG}"
    return 0
  fi
  docker push "${IMAGE_OPERATOR}:latest"
  docker push "${IMAGE_OPERATOR}:${VERSION}"
  docker push "${IMAGE_OPERATOR}:${VERSION}-${COMMIT}"
  docker push "${IMAGE_OPERATOR}:${HASH_TAG}"
  docker push "${IMAGE_OPERATOR}:demo-${YYYYMMDD}"
}

# ---------------------------------------------------------------------------
# Compose
# ---------------------------------------------------------------------------
COMPOSE_FILE_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/docker-compose/tfo-platform/docker-compose.yml"

compose_up() {
  header "Starting containers..."
  local profile_args=()
  for p in "${PROFILES[@]}"; do
    profile_args+=(--profile "$p")
  done

  echo "Profiles: ${profile_args[*]:-<none - operator only>}"
  docker compose -f "${COMPOSE_FILE_PATH}" "${profile_args[@]}" up -d

  echo ""
  echo "Running containers:"
  docker compose -f "${COMPOSE_FILE_PATH}" "${profile_args[@]}" ps
}

compose_down() {
  header "Stopping containers..."
  docker compose -f "${COMPOSE_FILE_PATH}" --profile core --profile monitoring --profile tools --profile all down
  echo "All containers stopped."
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
print_summary() {
  local action=$1
  echo "  [Operator] ${action}"
  if $IS_COMMIT_BUILD; then
    echo "  ${IMAGE_OPERATOR}:${VERSION}-${COMMIT}"
    echo "  ${IMAGE_OPERATOR}:${HASH_TAG}   (commit-hash build @${COMMIT})"
    return 0
  fi
  echo "  ${IMAGE_OPERATOR}:latest"
  echo "  ${IMAGE_OPERATOR}:${VERSION}"
  echo "  ${IMAGE_OPERATOR}:${VERSION}-${COMMIT}"
  echo "  ${IMAGE_OPERATOR}:${HASH_TAG}   (commit-hash build)"
  echo "  ${IMAGE_OPERATOR}:demo-${YYYYMMDD}"
}

# ---------------------------------------------------------------------------
# Parse args
# ---------------------------------------------------------------------------
DO_BUILD=false
DO_PUSH=false
DO_COMPLETE=false
DO_UP=false
DO_DOWN=false
NO_CACHE=false
PROFILES=()

while [[ $# -gt 0 ]]; do
  case $1 in
    -b|--build)    DO_BUILD=true;    shift   ;;
    -t|--tag)      VERSION="$2";     shift 2 ;;
    -sha|--sha)
      if [[ -z "${2:-}" || "${2:-}" == -* ]]; then
        echo "Error: -sha/--sha requires a commit hash argument."
        exit 1
      fi
      ARG_SHA="$2"; shift 2 ;;
    -p|--push)     DO_PUSH=true;     shift   ;;
    -c|--complete) DO_COMPLETE=true;  shift   ;;
    -n|--no-cache) NO_CACHE=true;     shift   ;;
    --profile)     PROFILES+=("$2");  shift 2 ;;
    --up)          DO_UP=true;        shift   ;;
    --down)        DO_DOWN=true;      shift   ;;
    -h|--help)     usage ;;
    *) echo "Unknown option: $1"; usage ;;
  esac
done

# --complete overrides: build + push
if $DO_COMPLETE; then
  DO_BUILD=true
  DO_PUSH=true
fi

# Default: build if no action flags given
if ! $DO_BUILD && ! $DO_PUSH && ! $DO_UP && ! $DO_DOWN; then
  DO_BUILD=true
fi

# ---------------------------------------------------------------------------
# Execute — Specific-commit mode setup (before any build)
# ---------------------------------------------------------------------------
if [[ -n "$ARG_SHA" ]]; then
  setup_commit_vars
fi

# ---------------------------------------------------------------------------
# Execute — Build & Tag
# ---------------------------------------------------------------------------
if $DO_BUILD; then
  [[ -n "$ARG_SHA" ]] && enter_worktree
  build_operator
  tag_image
fi

# ---------------------------------------------------------------------------
# Execute — Push
# ---------------------------------------------------------------------------
if $DO_PUSH; then
  push_image
fi

# ---------------------------------------------------------------------------
# Execute — Compose
# ---------------------------------------------------------------------------
if $DO_DOWN; then
  compose_down
fi

if $DO_UP; then
  compose_up
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
header "Done."
if $DO_BUILD; then
  print_summary "built+tagged"
fi
if $DO_PUSH; then
  print_summary "pushed"
fi
