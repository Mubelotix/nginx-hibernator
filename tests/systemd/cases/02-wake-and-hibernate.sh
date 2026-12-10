#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

start_test_container "wake-hibernate"
install_test_service "app-wake" 18081 "ExecStartPre=/bin/sleep 1"

write_nginx_conf <<'EOF'
load_module /usr/lib/nginx/modules/libhibernator.so;
user root;
worker_processes 2;
error_log /var/log/nginx/error.log info;
events {}
http {
  server {
    listen 80;
    location / {
      hibernator on;
      hibernator_service_name app-wake;
      hibernator_status_path /status;
      hibernator_check_port 18081;
      hibernator_up_check_interval 100ms;
      hibernator_starting_check_interval 100ms;
      hibernator_down_check_interval 100ms;
      hibernator_keep_alive 2s;
      proxy_pass http://127.0.0.1:18081;
    }
  }
}
EOF

wait_until 5 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"down\""'

# First request triggers systemd StartUnit and gets 503 landing page with Retry-After
cx '
  code=$(curl -s -D /tmp/hdr -o /tmp/body -w "%{http_code}" http://127.0.0.1/)
  test "$code" = 503
  grep -qi "^Retry-After:" /tmp/hdr
  grep -q "Server is Waking Up" /tmp/body
'

wait_until 10 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"up\""'
cx '
  curl -fsS http://127.0.0.1/ | grep -q "Hello from app-wake"
  test -s /var/lib/nginx/hibernator/startup-times-app-wake.txt
'

# Idle timeout stops the systemd service via D-Bus
wait_until 10 '! systemctl is-active --quiet app-wake.service'
wait_until 5 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"down\""'

# Second wake-up works and now reports a non-null ETA
cx '
  code=$(curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1/)
  test "$code" = 503
'
wait_until 10 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"up\""'
cx 'curl -fsS http://127.0.0.1/ | grep -q "Hello from app-wake"'
