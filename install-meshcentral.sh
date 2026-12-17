#!/usr/bin/env bash
# MeshCentral installer: MeshCentral + PostgreSQL + nginx (https) on one Ubuntu server.
#
#   curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/MeshCentral/main/install-meshcentral.sh | sudo bash
#
# What it does:
#   - Installs Node.js 22, PostgreSQL and nginx
#   - Creates the meshcentral database + user (random password)
#   - Installs MeshCentral (npm, official package) under /opt/meshcentral as its own system user
#   - nginx on 443 (https, self-signed until you add a real certificate) in front of MeshCentral; 80 redirects
#   - Creates the administrator account (random password) and turns OFF public sign-up
#   - Prints the login and saves it to /root/meshcentral-credentials.txt
#
# Run it again on a server where it is already installed: it only prints the login again.
# Options (environment variables):
#   MESH_NAME=mesh.example.com   DNS name agents and browsers use (default: this server's IP)
#   MESH_EXTRA_NAMES=a,b         more names/IPs the web page may be opened by (public IP behind NAT, a domain)
#   MESH_ADMIN=admin             administrator user name
set -euo pipefail

MESH_DIR=/opt/meshcentral
MESH_USER=meshcentral
MESH_PORT=4430            # MeshCentral listens on 127.0.0.1 only; nginx serves 443
DB_NAME=meshcentral
DB_USER=meshcentral
MESH_ADMIN="${MESH_ADMIN:-admin}"
CRED_FILE=/root/meshcentral-credentials.txt
NODE_MIN=22.21.1

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
warn() { echo -e "\033[1;33mWARNING: $*\033[0m"; }
die()  { echo -e "\033[1;31mERROR: $*\033[0m" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "Please run as root:  sudo bash $0"

server_ip() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'; }
rand() { local s; s="$(openssl rand -base64 48 | tr -d '/+=\n')"; echo "${s:0:${1:-20}}"; }

if [ -f "${CRED_FILE}" ] && systemctl is-active --quiet meshcentral 2>/dev/null; then
  log "MeshCentral is already installed on this server"
  cat "${CRED_FILE}"
  exit 0
fi

log "Checking the system"
. /etc/os-release
[ "${ID}" = ubuntu ] || [ "${ID}" = debian ] || die "This installer supports Ubuntu (22.04, 24.04, 26.04) and Debian 12/13."
echo "OS: ${PRETTY_NAME}   CPU: $(nproc) cores   RAM: $(free -m | awk 'NR==2{print $2}') MB"
for p in 80 443 ${MESH_PORT}; do
  if ss -ltnH "sport = :${p}" | grep -q .; then die "Port ${p} is already in use on this server."; fi
done
MESH_NAME="${MESH_NAME:-$(server_ip)}"
[ -n "${MESH_NAME}" ] || die "Could not find this server's IP. Run with MESH_NAME=<ip or dns name>."
# MeshCentral refuses its web page when it is opened by a name it does not know ("Invalid origin"): allow the
# server's own names and IPs, plus MESH_EXTRA_NAMES. A domain added later: add-meshcentral-name.sh.
ORIGINS="$( { echo "${MESH_NAME}"; hostname; hostname -f 2>/dev/null; hostname -I 2>/dev/null | tr ' ' '\n' | grep -v ':';
              echo "${MESH_EXTRA_NAMES:-}" | tr ',' '\n'; } | sed 's/[[:space:]]//g' | grep -v '^$' | sort -u \
            | awk 'BEGIN{ORS=""} {printf "%s\"%s\"", (NR>1?", ":""), $0}' )"

export DEBIAN_FRONTEND=noninteractive
log "Installing packages (PostgreSQL, nginx, Node.js)"
apt-get update -q
apt-get install -y -q curl ca-certificates gnupg openssl postgresql nginx >/dev/null
node_ok() { command -v node >/dev/null && [ "$(printf '%s\n' "${NODE_MIN}" "$(node -v | tr -d v)" | sort -V | head -1)" = "${NODE_MIN}" ]; }
if ! node_ok; then
  apt-get install -y -q nodejs npm >/dev/null 2>&1 || true
fi
if ! node_ok; then
  echo "Ubuntu's Node.js is older than ${NODE_MIN}: adding the NodeSource Node.js 22 repository"
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
  apt-get install -y -q nodejs >/dev/null
fi
node_ok || die "Node.js ${NODE_MIN} or newer is needed; found $(node -v 2>/dev/null || echo none)."
command -v npm >/dev/null || apt-get install -y -q npm >/dev/null
echo "Node.js $(node -v), npm $(npm -v)"

log "Creating the PostgreSQL database"
systemctl enable --now postgresql >/dev/null 2>&1
DB_PASS="$(rand 24)"
sudo -u postgres psql -v ON_ERROR_STOP=1 -q <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${DB_USER}') THEN
    CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}';
  ELSE
    ALTER ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}';
  END IF;
END \$\$;
SQL
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" | grep -q 1 \
  || sudo -u postgres createdb -O "${DB_USER}" "${DB_NAME}"

log "Installing MeshCentral"
id "${MESH_USER}" >/dev/null 2>&1 || useradd --system --home-dir "${MESH_DIR}" --shell /usr/sbin/nologin "${MESH_USER}"
install -d -o "${MESH_USER}" -g "${MESH_USER}" -m 750 "${MESH_DIR}" "${MESH_DIR}/meshcentral-data"
cd "${MESH_DIR}"
# npm runs as the meshcentral user, never as root (MeshCentral's own advice). pg is what MeshCentral loads for PostgreSQL.
sudo -u "${MESH_USER}" -H npm install --no-audit --no-fund --loglevel=error meshcentral pg@8.16.3 >/dev/null
MESH_VER="$(node -p "require('${MESH_DIR}/node_modules/meshcentral/package.json').version")"
echo "MeshCentral ${MESH_VER}"

cat > "${MESH_DIR}/meshcentral-data/config.json" <<JSON
{
  "\$schema": "https://raw.githubusercontent.com/Ylianst/MeshCentral/master/meshcentral-config-schema.json",
  "settings": {
    "cert": "${MESH_NAME}",
    "port": ${MESH_PORT},
    "portBind": "127.0.0.1",
    "aliasPort": 443,
    "redirPort": 0,
    "tlsOffload": "127.0.0.1",
    "trustedProxy": "127.0.0.1",
    "selfUpdate": false,
    "postgres": {
      "host": "127.0.0.1",
      "port": "5432",
      "user": "${DB_USER}",
      "password": "${DB_PASS}",
      "database": "${DB_NAME}"
    }
  },
  "domains": {
    "": {
      "title": "MeshCentral",
      "newAccounts": false,
      "allowedOrigin": [${ORIGINS}],
      "certUrl": "https://127.0.0.1:443/"
    }
  }
}
JSON
chown "${MESH_USER}:${MESH_USER}" "${MESH_DIR}/meshcentral-data/config.json"
chmod 600 "${MESH_DIR}/meshcentral-data/config.json"

log "Setting up nginx (https on 443)"
install -d -m 700 /etc/nginx/ssl
if [ ! -f /etc/nginx/ssl/meshcentral.pem ]; then
  san="DNS:${MESH_NAME}"; [[ "${MESH_NAME}" =~ ^[0-9.]+$ ]] && san="IP:${MESH_NAME}"
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=${MESH_NAME}" -addext "subjectAltName=${san}" \
    -keyout /etc/nginx/ssl/meshcentral-key.pem -out /etc/nginx/ssl/meshcentral.pem 2>/dev/null
  chmod 600 /etc/nginx/ssl/meshcentral-key.pem
fi
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/sites-available/meshcentral <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;
    ssl_certificate     /etc/nginx/ssl/meshcentral.pem;
    ssl_certificate_key /etc/nginx/ssl/meshcentral-key.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 500m;
    proxy_send_timeout 330s;
    proxy_read_timeout 330s;
    location / {
        proxy_pass http://127.0.0.1:${MESH_PORT};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$http_host;
        proxy_set_header X-Forwarded-Host \$http_host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
NGINX
ln -sf /etc/nginx/sites-available/meshcentral /etc/nginx/sites-enabled/meshcentral
nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx configuration test failed"; }
systemctl enable --now nginx >/dev/null 2>&1; systemctl reload nginx

log "Creating the administrator account"
ADMIN_PASS="$(rand 16)"
mesh() { sudo -u "${MESH_USER}" -H bash -c "cd ${MESH_DIR} && node node_modules/meshcentral $*"; }
# First start creates the database tables and downloads the agents; account commands need the server stopped.
cat > /etc/systemd/system/meshcentral.service <<UNIT
[Unit]
Description=MeshCentral server
After=network-online.target postgresql.service
Wants=network-online.target
Requires=postgresql.service

[Service]
Type=simple
User=${MESH_USER}
Group=${MESH_USER}
WorkingDirectory=${MESH_DIR}
ExecStart=/usr/bin/node ${MESH_DIR}/node_modules/meshcentral
Environment=NODE_ENV=production
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl start meshcentral
for _ in $(seq 1 90); do
  ss -ltnH "sport = :${MESH_PORT}" | grep -q . && break
  sleep 2
done
ss -ltnH "sport = :${MESH_PORT}" | grep -q . || { journalctl -u meshcentral -n 30 --no-pager; die "MeshCentral did not start."; }
systemctl stop meshcentral
mesh "--createaccount ${MESH_ADMIN} --pass '${ADMIN_PASS}' --email ${MESH_ADMIN}@localhost" | tail -2
mesh "--adminaccount ${MESH_ADMIN}" | tail -2
systemctl enable --now meshcentral >/dev/null 2>&1

code=000
for _ in $(seq 1 60); do
  code=$(curl -k -s -o /dev/null -w "%{http_code}" --max-time 5 https://127.0.0.1/ || true)
  [ "${code}" = 200 ] && break
  sleep 3
done
[ "${code}" = 200 ] && echo "nginx -> MeshCentral: OK" || warn "MeshCentral did not answer through nginx yet (HTTP ${code}). Check: systemctl status meshcentral nginx"

umask 077
cat > "${CRED_FILE}" <<CRED
MeshCentral ${MESH_VER} - installed $(date -u +'%Y-%m-%d %H:%M UTC')
Web:        https://${MESH_NAME}
User:       ${MESH_ADMIN}
Password:   ${ADMIN_PASS}
Database:   PostgreSQL ${DB_NAME} / user ${DB_USER} / password ${DB_PASS}
CRED
chmod 600 "${CRED_FILE}"
cat <<SUMMARY

======================================================================
 MeshCentral is installed and running.

  Web:            https://${MESH_NAME}
  User:           ${MESH_ADMIN}
  Password:       ${ADMIN_PASS}

  Database:       PostgreSQL "${DB_NAME}" (user ${DB_USER}, password ${DB_PASS})
  Saved to:       ${CRED_FILE}  (root only)
  Show it again:  sudo cat ${CRED_FILE}

  Public sign-up is OFF: only the administrator creates accounts.
  The certificate is self-signed: the browser warns the first time.
  Add a real one: replace /etc/nginx/ssl/meshcentral*.pem, then
  sudo systemctl reload nginx && sudo systemctl restart meshcentral
======================================================================
SUMMARY
