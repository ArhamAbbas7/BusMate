#!/usr/bin/env bash
# Runs ON the EC2 server (as root, via deploy.sh). Idempotent: installs Node.js, Caddy and the
# systemd services the first time, and only checks them afterwards.
set -euo pipefail
HOST=$1
REGION=${2:-ap-south-1}
NODE_MAJOR=${NODE_MAJOR:-24}
APP=/opt/busmate

# --- 1 GB swap: npm install needs it on a 1 GB t3.micro
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q /swapfile /etc/fstab || echo '/swapfile none swap defaults 0 0' >>/etc/fstab
fi

# --- Node.js (official build from nodejs.org, checksum verified)
if ! /usr/local/bin/node --version 2>/dev/null | grep -q "^v$NODE_MAJOR\."; then
  cd /tmp
  BASE="https://nodejs.org/dist/latest-v$NODE_MAJOR.x"
  curl -fsSLO "$BASE/SHASUMS256.txt"
  FILE=$(grep -o "node-v[0-9.]*-linux-x64.tar.xz" SHASUMS256.txt | head -1)
  curl -fsSLO "$BASE/$FILE"
  grep " $FILE\$" SHASUMS256.txt | sha256sum -c -
  tar -xJf "$FILE" -C /usr/local --strip-components=1 --exclude='*.md' --exclude=LICENSE
  rm -f "$FILE" SHASUMS256.txt
fi
echo "node $(/usr/local/bin/node --version)"

# --- Caddy (reverse proxy with automatic HTTPS), official release binary
if ! command -v caddy >/dev/null; then
  VER=$(curl -fsSL https://api.github.com/repos/caddyserver/caddy/releases/latest | grep -o '"tag_name": *"v[^"]*"' | grep -o 'v[0-9.]*')
  cd /tmp
  curl -fsSLO "https://github.com/caddyserver/caddy/releases/download/$VER/caddy_${VER#v}_linux_amd64.tar.gz"
  curl -fsSLO "https://github.com/caddyserver/caddy/releases/download/$VER/caddy_${VER#v}_checksums.txt"
  grep " caddy_${VER#v}_linux_amd64.tar.gz\$" "caddy_${VER#v}_checksums.txt" | sha512sum -c -
  tar -xzf "caddy_${VER#v}_linux_amd64.tar.gz" caddy && install -m 755 caddy /usr/local/bin/caddy
  rm -f caddy "caddy_${VER#v}"_*
  id caddy >/dev/null 2>&1 || useradd --system --home /var/lib/caddy --create-home --shell /sbin/nologin caddy
fi
echo "caddy $(caddy version | cut -d' ' -f1)"

# --- App user and folders. Data (database + uploads) lives outside the code so deploys never touch it.
id busmate >/dev/null 2>&1 || useradd --system --home $APP --shell /sbin/nologin busmate
mkdir -p $APP/releases $APP/data/uploads $APP/bin /etc/caddy /var/log/busmate
chown -R busmate:busmate $APP/data /var/log/busmate

# --- Secrets come from SSM Parameter Store (/busmate/prod/*) through the server's IAM role, at every start
cat >$APP/bin/load-secrets.sh <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
REGION=$1
OUT=/run/busmate/secrets.env
aws ssm get-parameters-by-path --region "$REGION" --path /busmate/prod --with-decryption \
  --query 'Parameters[].[Name,Value]' --output text | awk -F'\t' '{ n = $1; sub(".*/", "", n); print n "=" $2 }' >"$OUT.tmp"
grep -q '^JWT_SECRET=' "$OUT.tmp" || { echo "JWT_SECRET missing in SSM /busmate/prod" >&2; exit 1; }
install -m 600 -o busmate -g busmate "$OUT.tmp" "$OUT"
rm -f "$OUT.tmp"
SCRIPT
chmod 750 $APP/bin/load-secrets.sh

# --- App log file (shipped to CloudWatch Logs by the agent), rotated daily
cat >/etc/logrotate.d/busmate <<'CONF'
/var/log/busmate/*.log {
  daily
  rotate 7
  compress
  missingok
  notifempty
  copytruncate
}
CONF

# --- CloudWatch agent: app log -> /busmate/app, memory + disk metrics -> CWAgent namespace
rpm -q amazon-cloudwatch-agent >/dev/null 2>&1 || dnf install -y -q amazon-cloudwatch-agent
mkdir -p /opt/aws/amazon-cloudwatch-agent/etc
cat >/opt/aws/amazon-cloudwatch-agent/etc/busmate.json <<'CONF'
{
  "agent": { "metrics_collection_interval": 60, "run_as_user": "root" },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          { "file_path": "/var/log/busmate/app.log", "log_group_name": "/busmate/app", "log_stream_name": "{instance_id}", "retention_in_days": 30 }
        ]
      }
    }
  },
  "metrics": {
    "append_dimensions": { "InstanceId": "${aws:InstanceId}" },
    "metrics_collected": {
      "mem": { "measurement": ["mem_used_percent"] },
      "disk": { "measurement": ["used_percent"], "resources": ["/"] }
    }
  }
}
CONF
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s \
  -c file:/opt/aws/amazon-cloudwatch-agent/etc/busmate.json >/dev/null

cat >/etc/caddy/Caddyfile <<EOF
$HOST {
	encode zstd gzip
	reverse_proxy 127.0.0.1:4000
}
EOF

cat >/etc/systemd/system/busmate.service <<'EOF'
[Unit]
Description=BusMate (EV Bus Live)
After=network-online.target
Wants=network-online.target

[Service]
User=busmate
WorkingDirectory=/opt/busmate/current/backend
EnvironmentFile=/opt/busmate/.env
# secrets.env is written by ExecStartPre; "-" lets systemd start without it, then it is read before ExecStart
EnvironmentFile=-/run/busmate/secrets.env
Environment=NODE_ENV=production
RuntimeDirectory=busmate
ExecStartPre=+/opt/busmate/bin/load-secrets.sh REGION_PLACEHOLDER
ExecStart=/usr/local/bin/node src/index.js
StandardOutput=append:/var/log/busmate/app.log
StandardError=append:/var/log/busmate/app.log
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/opt/busmate/data /var/log/busmate
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

sed -i "s/REGION_PLACEHOLDER/$REGION/" /etc/systemd/system/busmate.service

cat >/etc/systemd/system/caddy.service <<'EOF'
[Unit]
Description=Caddy
After=network-online.target
Wants=network-online.target

[Service]
User=caddy
Group=caddy
ExecStart=/usr/local/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile --force
Restart=on-failure
AmbientCapabilities=CAP_NET_BIND_SERVICE
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now caddy >/dev/null 2>&1
systemctl reload caddy || systemctl restart caddy
