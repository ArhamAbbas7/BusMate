#!/usr/bin/env bash
# Runs ON the EC2 server (as root, via deploy.sh). Idempotent: installs Node.js, Caddy and the
# systemd services the first time, and only checks them afterwards.
set -euo pipefail
HOST=$1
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
mkdir -p $APP/releases $APP/data/uploads /etc/caddy
chown -R busmate:busmate $APP/data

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
Environment=NODE_ENV=production
ExecStart=/usr/local/bin/node src/index.js
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/opt/busmate/data
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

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
