#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

start_test_container "activity-http"
install_test_service "app-http" 18081

cx '
  cat > /opt/test/http-probe.py <<'\''PY'\''
#!/usr/bin/env python3
import http.server, pathlib, socketserver
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(int(pathlib.Path("/tmp/http-probe-code").read_text().strip()))
        self.end_headers()
    def log_message(self, *args): pass
socketserver.TCPServer(("127.0.0.1", 19090), H).serve_forever()
PY
  chmod 0755 /opt/test/http-probe.py
  echo 409 > /tmp/http-probe-code
  nohup /opt/test/http-probe.py >/dev/null 2>&1 &
  systemctl start app-http.service
'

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
      hibernator_service_name app-http;
      hibernator_status_path /status;
      hibernator_check_port 18081;
      hibernator_up_check_interval 100ms;
      hibernator_down_check_interval 100ms;
      hibernator_keep_alive 2s;
      hibernator_activity_check http://127.0.0.1:19090/ready-to-stop;
      hibernator_activity_check_timeout 2s;
      hibernator_activity_check_on_error keep_alive;
      proxy_pass http://127.0.0.1:18081;
    }
  }
}
EOF

wait_until 5 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"up\""'
cx 'curl -fsS http://127.0.0.1/ | grep -q "Hello from app-http"'

# 409 Conflict keeps the service alive
wait_until 5 'grep -q "keeping service app-http alive due to inner activity" /var/log/nginx/error.log'
cx 'systemctl is-active --quiet app-http.service'

# 200 OK is treated as probe error: logged and kept alive under on_error=keep_alive
cx 'echo 200 > /tmp/http-probe-code'
wait_until 5 'grep -q "unexpected HTTP status 200" /var/log/nginx/error.log'
cx 'systemctl is-active --quiet app-http.service'

# 204 No Content stops the service
cx 'echo 204 > /tmp/http-probe-code'
wait_until 8 '! systemctl is-active --quiet app-http.service'
