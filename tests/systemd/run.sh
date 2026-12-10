#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=tests/systemd/lib.sh
source "$SCRIPT_DIR/lib.sh"

BASE_IMAGE="${BASE_IMAGE:-nginx-hibernator-systemd:base}"
TEST_IMAGE="${TEST_IMAGE:-nginx-hibernator-systemd-test:local}"
DEB_FILE="${DEB_FILE:-$(find "$REPO_DIR/target/docker" -maxdepth 1 -type f -name '*.deb' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2- || true)}"

if [[ -z "$DEB_FILE" || ! -f "$DEB_FILE" ]]; then
  printf 'Error: No .deb package found in target/docker (run ./scripts/debian-build.sh first or set DEB_FILE)\n' >&2
  exit 1
fi

log() {
  printf '[systemd-tests] %s\n' "$*"
}

build_test_image() {
  if [[ "${SKIP_IMAGE_BUILD:-0}" == "1" ]]; then
    return 0
  fi

  log "building base systemd image ($BASE_IMAGE)"
  "$CONTAINER_CLI" build -q -t "$BASE_IMAGE" -f "$REPO_DIR/trixie-systemd.Dockerfile" "$REPO_DIR" >/dev/null

  local stage_dir
  stage_dir="$(mktemp -d)"
  trap 'rm -rf "$stage_dir"' RETURN

  cp "$DEB_FILE" "$stage_dir/package.deb"
  cp "$REPO_DIR/tests/test-service.py" "$stage_dir/test-service.py"
  cp -a "$REPO_DIR/landing" "$stage_dir/landing"
  cp "$SCRIPT_DIR/Dockerfile" "$stage_dir/Dockerfile"

  log "building test image ($TEST_IMAGE) with $(basename "$DEB_FILE")"
  "$CONTAINER_CLI" build -q --build-arg "BASE_IMAGE=$BASE_IMAGE" -t "$TEST_IMAGE" "$stage_dir" >/dev/null
}

matches_filter() {
  local name="$1"
  shift
  if [[ $# -eq 0 ]]; then
    return 0
  fi
  for pattern in "$@"; do
    if [[ "$name" == *"$pattern"* ]]; then
      return 0
    fi
  done
  return 1
}

build_test_image

passed=0
failed=0

for case_file in "$SCRIPT_DIR/cases/"*.sh; do
  case_name="$(basename "$case_file" .sh)"
  if ! matches_filter "$case_name" "$@"; then
    continue
  fi

  log "running $case_name"
  start_ts="$(date +%s)"
  if TEST_IMAGE="$TEST_IMAGE" CONTAINER_CLI="$CONTAINER_CLI" bash "$case_file"; then
    elapsed=$(( $(date +%s) - start_ts ))
    log "PASS $case_name (${elapsed}s)"
    passed=$((passed + 1))
  else
    elapsed=$(( $(date +%s) - start_ts ))
    log "FAIL $case_name (${elapsed}s)"
    failed=$((failed + 1))
  fi
done

log "summary: $passed passed, $failed failed"
if [[ "$passed" -eq 0 && "$failed" -eq 0 ]]; then
  printf 'Error: no test cases matched\n' >&2
  exit 1
fi
[[ "$failed" -eq 0 ]]
