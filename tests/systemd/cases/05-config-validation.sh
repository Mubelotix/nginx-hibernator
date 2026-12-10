#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

start_test_container "config-validation"

cx '
  expect_invalid() {
    local label="$1"
    cat > /tmp/test.conf
    if nginx -t -c /tmp/test.conf >/dev/null 2>&1; then
      echo "Expected nginx -t failure for: $label" >&2
      return 1
    fi
  }

  expect_valid() {
    local label="$1"
    cat > /tmp/test.conf
    if ! nginx -t -c /tmp/test.conf >/dev/null 2>&1; then
      echo "Expected nginx -t success for: $label" >&2
      nginx -t -c /tmp/test.conf || true
      return 1
    fi
  }

  expect_invalid "https activity check" <<'\''EOF'\''
load_module /usr/lib/nginx/modules/libhibernator.so;
events {}
http { server { listen 80; location / {
  hibernator on;
  hibernator_activity_check https://127.0.0.1/idle;
  proxy_pass http://127.0.0.1:18081;
} } }
EOF

  expect_invalid "relative unix socket" <<'\''EOF'\''
load_module /usr/lib/nginx/modules/libhibernator.so;
events {}
http { server { listen 80; location / {
  hibernator on;
  hibernator_activity_check unix:relative.sock;
  proxy_pass http://127.0.0.1:18081;
} } }
EOF

  expect_invalid "zero activity timeout" <<'\''EOF'\''
load_module /usr/lib/nginx/modules/libhibernator.so;
events {}
http { server { listen 80; location / {
  hibernator on;
  hibernator_activity_check unix:/run/probe.sock;
  hibernator_activity_check_timeout 0s;
  proxy_pass http://127.0.0.1:18081;
} } }
EOF

  expect_invalid "invalid on_error value" <<'\''EOF'\''
load_module /usr/lib/nginx/modules/libhibernator.so;
events {}
http { server { listen 80; location / {
  hibernator on;
  hibernator_activity_check_on_error ignore;
  proxy_pass http://127.0.0.1:18081;
} } }
EOF

  expect_invalid "checkpoint_bypass without checkpoint on" <<'\''EOF'\''
load_module /usr/lib/nginx/modules/libhibernator.so;
events {}
http { server { listen 80; location / {
  hibernator on;
  hibernator_checkpoint_bypass X-Bypass;
  proxy_pass http://127.0.0.1:18081;
} } }
EOF

  expect_valid "valid activity check and off override" <<'\''EOF'\''
load_module /usr/lib/nginx/modules/libhibernator.so;
events {}
http { server { listen 80;
  location /a/ {
    hibernator on;
    hibernator_service_name svc-a;
    hibernator_check_port 18081;
    hibernator_activity_check http://127.0.0.1:9090/ready-to-stop;
    hibernator_activity_check_timeout 3s;
    hibernator_activity_check_on_error keep_alive;
    proxy_pass http://127.0.0.1:18081;
  }
  location /b/ {
    hibernator on;
    hibernator_service_name svc-b;
    hibernator_check_port 18082;
    hibernator_activity_check off;
    proxy_pass http://127.0.0.1:18082;
  }
} }
EOF
'
