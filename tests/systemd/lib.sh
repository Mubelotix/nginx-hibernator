#!/usr/bin/env bash
# Shared helpers for systemd integration test cases.

TEST_IMAGE="${TEST_IMAGE:-nginx-hibernator-systemd-test:local}"
TEST_CONTAINER=""

detect_container_cli() {
  if [[ -n "${CONTAINER_CLI:-}" ]]; then
    printf '%s\n' "$CONTAINER_CLI"
    return
  fi
  if command -v docker >/dev/null 2>&1; then
    printf 'docker\n'
  elif command -v podman >/dev/null 2>&1; then
    printf 'podman\n'
  else
    printf 'Error: docker or podman is required\n' >&2
    exit 1
  fi
}

CONTAINER_CLI="$(detect_container_cli)"

is_podman() {
  "$CONTAINER_CLI" --version 2>/dev/null | grep -qi podman
}

cleanup_test_container() {
  if [[ -n "${TEST_CONTAINER:-}" ]]; then
    "$CONTAINER_CLI" rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
    TEST_CONTAINER=""
  fi
}

dump_container_diagnostics() {
  if [[ -z "${TEST_CONTAINER:-}" ]]; then
    return
  fi
  printf '\n--- Container diagnostics (%s) ---\n' "$TEST_CONTAINER" >&2
  "$CONTAINER_CLI" exec "$TEST_CONTAINER" bash -c '
    echo "=== /var/log/nginx/error.log ==="
    cat /var/log/nginx/error.log 2>/dev/null || true
    echo "=== systemctl --failed ==="
    systemctl --failed --no-pager 2>/dev/null || true
  ' >&2 || true
}

start_test_container() {
  local case_name="$1"
  TEST_CONTAINER="hibernator-test-${case_name}-$$"

  local -a runtime_flags=(
    --cgroupns=host
    --tmpfs /run
    --tmpfs /run/lock
    --volume /sys/fs/cgroup:/sys/fs/cgroup:rw
  )
  if is_podman; then
    runtime_flags+=(--systemd=always)
  else
    runtime_flags+=(--privileged)
  fi

  trap 'rc=$?; if [[ $rc -ne 0 ]]; then dump_container_diagnostics; fi; cleanup_test_container; exit $rc' EXIT

  "$CONTAINER_CLI" run -d --name "$TEST_CONTAINER" "${runtime_flags[@]}" "$TEST_IMAGE" >/dev/null

  for _ in $(seq 1 40); do
    if "$CONTAINER_CLI" exec "$TEST_CONTAINER" systemctl is-active --quiet dbus 2>/dev/null; then
      return 0
    fi
    sleep 0.5
  done

  printf 'Timed out waiting for systemd/dbus in %s\n' "$TEST_CONTAINER" >&2
  return 1
}

cx() {
  "$CONTAINER_CLI" exec -i "$TEST_CONTAINER" bash -euo pipefail -c "$1"
}

write_nginx_conf() {
  "$CONTAINER_CLI" exec -i "$TEST_CONTAINER" tee /etc/nginx/nginx.conf >/dev/null
  cx 'nginx -t && nginx'
}

reload_nginx_conf() {
  "$CONTAINER_CLI" exec -i "$TEST_CONTAINER" tee /etc/nginx/nginx.conf >/dev/null
  cx 'nginx -t && nginx -s reload'
}

install_test_service() {
  local unit_name="$1"
  local port="$2"
  local extra="${3:-}"
  "$CONTAINER_CLI" exec -i "$TEST_CONTAINER" tee "/etc/systemd/system/${unit_name}.service" >/dev/null <<EOF
[Unit]
Description=Test service ${unit_name}
After=network.target

[Service]
Type=simple
${extra}
ExecStart=/usr/bin/python3 /opt/test/test-service.py ${port} ${unit_name}
Restart=no
EOF
  cx 'systemctl daemon-reload'
}

wait_until() {
  local timeout_secs="$1"
  local script="$2"
  local attempts=$((timeout_secs * 5))
  for _ in $(seq 1 "$attempts"); do
    if cx "$script" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  printf 'Timed out after %ss waiting for: %s\n' "$timeout_secs" "$script" >&2
  return 1
}
