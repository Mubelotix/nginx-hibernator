#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib.sh"

start_test_container "activity-unix"
install_test_service "app-unix" 18081

cx '
  useradd -r -s /usr/sbin/nologin probeuser
  mkdir -p /var/lib/probeuser /run/hibernator-probes
  echo "ACTIVE" > /var/lib/probeuser/state
  chown -R probeuser:probeuser /var/lib/probeuser
  chmod 0600 /var/lib/probeuser/state

  cat > /opt/test/probe-script.py <<'\''PY'\''
#!/usr/bin/env python3
import pathlib
print(pathlib.Path("/var/lib/probeuser/state").read_text().strip())
PY
  chmod 0755 /opt/test/probe-script.py

  cat > /etc/systemd/system/hibernator-probe-unix.socket <<'\''EOF'\''
[Socket]
ListenStream=/run/hibernator-probes/unix.sock
SocketUser=probeuser
SocketGroup=www-data
SocketMode=0660
Accept=yes
[Install]
WantedBy=sockets.target
EOF

  cat > /etc/systemd/system/hibernator-probe-unix@.service <<'\''EOF'\''
[Service]
Type=oneshot
User=probeuser
TimeoutStartSec=5s
ExecStart=/opt/test/probe-script.py
StandardOutput=socket
StandardError=journal
EOF

  systemctl daemon-reload
  systemctl enable --now hibernator-probe-unix.socket
  systemctl start app-unix.service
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
      hibernator_service_name app-unix;
      hibernator_status_path /status;
      hibernator_check_port 18081;
      hibernator_up_check_interval 100ms;
      hibernator_down_check_interval 100ms;
      hibernator_keep_alive 2s;
      hibernator_activity_check unix:/run/hibernator-probes/unix.sock;
      hibernator_activity_check_timeout 2s;
      proxy_pass http://127.0.0.1:18081;
    }
  }
}
EOF

wait_until 5 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"up\""'
cx 'curl -fsS http://127.0.0.1/ | grep -q "Hello from app-unix"'

# ACTIVE keeps the service alive well past keep_alive=2s
wait_until 5 'grep -q "keeping service app-unix alive due to inner activity" /var/log/nginx/error.log'
cx 'systemctl is-active --quiet app-unix.service'

# Unrecognized output stops the service by default (on_error=stop)
cx 'echo "UNKNOWN" > /var/lib/probeuser/state'
wait_until 8 '! systemctl is-active --quiet app-unix.service'
cx 'grep -q "stopping anyway" /var/log/nginx/error.log'

# With on_error=keep_alive, UNKNOWN keeps the service running and only IDLE stops it
cx ': > /var/log/nginx/error.log && systemctl start app-unix.service'
reload_nginx_conf <<'EOF'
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
      hibernator_service_name app-unix;
      hibernator_status_path /status;
      hibernator_check_port 18081;
      hibernator_up_check_interval 100ms;
      hibernator_down_check_interval 100ms;
      hibernator_keep_alive 2s;
      hibernator_activity_check unix:/run/hibernator-probes/unix.sock;
      hibernator_activity_check_timeout 2s;
      hibernator_activity_check_on_error keep_alive;
      proxy_pass http://127.0.0.1:18081;
    }
  }
}
EOF

wait_until 5 'curl -fsS http://127.0.0.1/status | grep -q "\"status\":\"up\""'
cx 'curl -fsS http://127.0.0.1/ | grep -q "Hello from app-unix"'
wait_until 5 'grep -q "keeping service alive" /var/log/nginx/error.log'
cx 'systemctl is-active --quiet app-unix.service'

cx 'echo "IDLE" > /var/lib/probeuser/state'
wait_until 8 '! systemctl is-active --quiet app-unix.service'
