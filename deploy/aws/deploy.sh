#!/usr/bin/env bash
# Ship the current code to the EC2 server made by provision.sh. Run it again for every update.
#
#   bash deploy/aws/deploy.sh
#
# Production settings = backend/.env, with deploy/aws/.state/overrides.env applied on top
# (public URL, data folders, a JWT secret of its own). Edit overrides.env to change production only.
# Database and uploads live in /opt/busmate/data on the server and survive every deploy.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
STATE=.state
[ -f "$STATE/server.env" ] || { echo "Run deploy/aws/provision.sh first."; exit 1; }
# shellcheck disable=SC1091
source "$STATE/server.env"
SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE/known_hosts" -o ConnectTimeout=10)
on_server() { ssh "${SSH_OPTS[@]}" "ec2-user@$IP" "$@"; }
rand() { node -e "console.log(require('crypto').randomBytes($1).toString('base64url'))"; }

# --- Production-only settings, created once
if [ ! -f "$STATE/overrides.env" ]; then
  cat >"$STATE/overrides.env" <<EOF
PORT=4000
PUBLIC_BASE_URL=https://$HOST
JWT_SECRET=$(rand 48)
PGLITE_DIR=/opt/busmate/data/pglite
UPLOAD_DIR=/opt/busmate/data/uploads
SEED_ON_EMPTY=true
CORS_ORIGIN=
EOF
  echo "Created $STATE/overrides.env"
fi
# New passwords for the demo accounts the first start creates (their README passwords are public)
if [ ! -f "$STATE/credentials.txt" ]; then
  {
    echo "arham $(rand 15)" # the developer and the EV Services admin share this sign-in name
    echo "admin@urbantransit.local $(rand 15)"
  } >"$STATE/credentials.txt"
fi

# --- Build the env file: backend/.env minus anything overridden, then the overrides
KEYS=$(grep -oE '^[A-Z_]+=' "$STATE/overrides.env" | tr -d = | paste -sd'|')
{
  grep -E '^[A-Z_]+=' "$ROOT/backend/.env" | tr -d '\r' | grep -vE "^($KEYS)="
  tr -d '\r' <"$STATE/overrides.env"
  # Managed AWS services made by cloud-services.sh (the server reaches them through its IAM role, no keys)
  if [ -f "$STATE/cloud.env" ]; then
    source "$STATE/cloud.env"
    echo "AWS_REGION=$REGION"
    echo "S3_BUCKET=$BUCKET"
    echo "DYNAMODB_GPS_TABLE=$TABLE"
  fi
} | grep -vE '^(JWT_SECRET|WHATSAPP_TOKEN)=' >"$STATE/production.env" # secrets live in SSM Parameter Store

# --- Package the code: every file git knows about or would track, minus local-only folders
echo "Packaging..."
(cd "$ROOT" && git ls-files -co --exclude-standard | grep -vE '^(\.vscode/|deploy/|docs/|access token/|backend/test/)|\.docx$' | tar -czf "deploy/aws/$STATE/release.tgz" -T -)

echo "Uploading to $IP..."
scp -q "${SSH_OPTS[@]}" "$STATE/release.tgz" server-setup.sh "$STATE/production.env" "$STATE/credentials.txt" "ec2-user@$IP:/tmp/"

on_server "sudo bash -s" <<EOF
set -euo pipefail
bash /tmp/server-setup.sh '$HOST' '$REGION'
APP=/opt/busmate
REL=\$APP/releases/\$(date +%Y%m%d-%H%M%S)
mkdir -p "\$REL"
tar -xzf /tmp/release.tgz -C "\$REL"
cd "\$REL"
echo "Installing packages..."
/usr/local/bin/npm ci --omit=dev --no-audit --no-fund --loglevel=error
install -m 640 -o root -g busmate /tmp/production.env \$APP/.env
ln -sfn "\$REL" \$APP/current

health() {
  for _ in \$(seq 1 60); do curl -fs http://127.0.0.1:4000/api/health >/dev/null && return 0; sleep 1; done
  journalctl -u busmate -n 40 --no-pager; return 1
}
systemctl enable busmate >/dev/null 2>&1
systemctl restart busmate
health

# First deploy only: replace the demo passwords (server stopped: the embedded database allows one process)
if [ ! -f \$APP/data/.demo-passwords-replaced ]; then
  systemctl stop busmate
  sudo -u busmate bash -c "set -a; source \$APP/.env; cd \$APP/current/backend; /usr/local/bin/node src/scripts/set-passwords.js" </tmp/credentials.txt
  touch \$APP/data/.demo-passwords-replaced
  systemctl start busmate
  health
fi
rm -f /tmp/release.tgz /tmp/production.env /tmp/credentials.txt /tmp/server-setup.sh

# Keep the last 3 releases for a quick rollback
ls -1dt \$APP/releases/* | tail -n +4 | xargs -r rm -rf
echo "Running release \$(basename "\$REL")"
EOF

echo "Checking https://$HOST ..."
for _ in $(seq 1 30); do
  if curl -fs "https://$HOST/api/health" >/dev/null; then
    echo
    echo "Live at https://$HOST"
    echo "Logins for the demo accounts: deploy/aws/.state/credentials.txt"
    exit 0
  fi
  sleep 2
done
echo "The app runs, but https://$HOST is not answering yet (the certificate can take a minute)."
echo "Logs: ssh -i deploy/aws/$KEY ec2-user@$IP 'sudo journalctl -u caddy -n 50'"
