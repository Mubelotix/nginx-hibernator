#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

start_test_container "status-checkpoint"
install_test_service "app-cp" 18081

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
      hibernator_service_name app-cp;
      hibernator_status_path /status;
      hibernator_check_port 18081;
      hibernator_up_check_interval 100ms;
      hibernator_starting_check_interval 100ms;
      hibernator_down_check_interval 100ms;
      hibernator_keep_alive 30s;
      hibernator_checkpoint on;
      hibernator_checkpoint_bypass "X-Auto starts_with=trusted-";
      proxy_pass http://127.0.0.1:18081;
    }
  }
}
EOF

wait_until 5 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"down\""'

# Polling status (GET/HEAD) and regular GET must stay on checkpoint without starting the service
cx '
  headers=$(curl -s -D - -o /tmp/status.json http://127.0.0.1/status)
  echo "$headers" | grep -qi "^Cache-Control: no-store"
  python3 -c "import json; assert json.load(open(\"/tmp/status.json\")) == {\"status\": \"down\", \"eta_seconds\": None}"

  code=$(curl -s -o /tmp/cp.html -w "%{http_code}" http://127.0.0.1/)
  test "$code" = 503
  grep -q "Enter Site" /tmp/cp.html
  ! systemctl is-active --quiet app-cp.service
'

# Bypass header starts the service and serves the landing page until ready
cx '
  code=$(curl -s -H "X-Auto: trusted-ci" -o /tmp/landing.html -w "%{http_code}" http://127.0.0.1/)
  test "$code" = 503
  grep -q "Server is Waking Up" /tmp/landing.html
'

wait_until 10 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"up\""'
cx 'curl -fsS http://127.0.0.1/ | grep -q "Hello from app-cp"'
