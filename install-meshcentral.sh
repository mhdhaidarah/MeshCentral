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
# Run it again on a server where it is already installed: it prints the server information and the login again
# (if the saved login was lost, it sets a new administrator password and prints that).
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
LOG=/var/log/meshcentral-install.log
# ------------------------------------------------------------------ progress (shows the person it is working)
# Every long step runs in the background with its output in ${LOG}; the screen shows a progress bar (apt) or a
# spinner with the elapsed time (and, for steps that report progress, each progress line in full). A failed step prints the end of the log and stops.
echo "==== $(date -u +"%F %T UTC")" >> "${LOG}"; chmod 600 "${LOG}"
TTY_OUT=0; [ -t 2 ] && TTY_OUT=1
# The real width of the person's terminal, followed on resize. Only bash's own checkwinsize is used: under
# sudo-rs (Ubuntu 26.04) any stty/tput or terminal read from a child process is stopped and the installer freezes.
shopt -s checkwinsize
_cols() { /bin/true; COLS="${COLUMNS:-100}"; [ "${COLS}" -ge 40 ] 2>/dev/null || COLS=100; }
_cols
_line() { printf '\r\033[K%s' "${1:0:$((COLS - 1))}" >&2; }
_bar() {   # _bar <percent> <text>
  local p="$1" w=24 f; [ "${p}" -gt 100 ] && p=100; f=$((p * w / 100))
  _line "  [$(printf '%*s' "${f}" '' | tr ' ' '#')$(printf '%*s' $((w - f)) '' | tr ' ' '.')] $(printf '%3d' "${p}")%  $2"
}
_fail() {  # _fail <label> <exit code>
  echo >&2; echo -e "\033[1;31m  x ${1} failed (exit ${2}). Last lines of ${LOG}:\033[0m" >&2
  tail -n 25 "${LOG}" | sed 's/^/    /' >&2
  die "${1} failed. Full log: ${LOG}"
}
_done() { [ ${TTY_OUT} = 1 ] && _line ""; [ ${TTY_OUT} = 1 ] && printf '\r' >&2; echo -e "  \033[1;32mok\033[0m ${1} ($(( SECONDS - $2 ))s)" >&2; }
_watch() { # _watch <pid> <label> <start>: spinner + elapsed time until <pid> ends. With STEP_SHOW=<regex> set,
           # every new log line that matches is printed in full above the spinner (nothing is cut).
  local pid="$1" label="$2" t0="$3" i=0 s='|/-\' last=0 seen
  seen="$(wc -l < "${LOG}")"
  _show_new() {
    local n; n="$(wc -l < "${LOG}")"
    [ "${n}" -gt "${seen}" ] || return 0
    [ ${TTY_OUT} = 1 ] && _line ""
    sed -n "$((seen + 1)),${n}p" "${LOG}" | tr -d '\r' | grep -E "${STEP_SHOW}" \
      | sed -E 's#^[0-9]{2}/[0-9]{2}/[0-9]{4} ##; s#^#    #' >&2 || true
    seen="${n}"
  }
  trap 'kill "${pid}" 2>/dev/null; echo >&2; die "Stopped."' INT TERM
  [ ${TTY_OUT} = 1 ] || echo "  ... ${label}" >&2
  while kill -0 "${pid}" 2>/dev/null; do
    [ -n "${STEP_SHOW:-}" ] && _show_new
    if [ ${TTY_OUT} = 1 ]; then
      (( i % 8 )) || _cols
      _line "  ${s:i++%4:1} ${label}  ($(( SECONDS - t0 ))s)"
      sleep 0.25
    else
      sleep 1; if [ $(( SECONDS - last )) -ge 30 ]; then last=${SECONDS}; echo "  ... still working: ${label} ($(( SECONDS - t0 ))s)" >&2; fi
    fi
  done
  [ -n "${STEP_SHOW:-}" ] && _show_new
  trap - INT TERM
}
step() {   # step "<label>" command [args...]   (a shell function works too)
  local label="$1" t0=${SECONDS} pid rc=0; shift
  echo "---- ${label}: $*" >> "${LOG}"
  "$@" < /dev/null >> "${LOG}" 2>&1 &
  pid=$!
  _watch "${pid}" "${label}" "${t0}"
  wait "${pid}" || rc=$?
  [ ${rc} = 0 ] || _fail "${label}" "${rc}"
  _done "${label}" "${t0}"
}
apt_step() { # apt_step "<label>" <apt-get arguments>: a real progress bar, downloads then installs
  local label="$1" t0=${SECONDS} pid rc=0 fifo kind pkg pct msg last=-1; shift
  fifo="$(mktemp -u)"; mkfifo -m 600 "${fifo}"
  echo "---- ${label}: apt-get $*" >> "${LOG}"
  DEBIAN_FRONTEND=noninteractive apt-get -y -q -o APT::Status-Fd=3 "$@" < /dev/null 3> "${fifo}" >> "${LOG}" 2>&1 &
  pid=$!
  trap 'kill "${pid}" 2>/dev/null; rm -f "${fifo}"; echo >&2; die "Stopped."' INT TERM
  [ ${TTY_OUT} = 1 ] && _bar 0 "${label}"
  while IFS=: read -r kind pkg pct msg; do
    pct="${pct%%.*}"; [[ "${pct}" =~ ^[0-9]+$ ]] || continue
    case "${kind}" in
      dlstatus) [ ${TTY_OUT} = 1 ] && _bar "${pct}" "Downloading  ${msg}" ;;
      pmstatus) [ ${TTY_OUT} = 1 ] && _bar "${pct}" "Installing   ${pkg}" ;;
      *) continue ;;
    esac
    if [ ${TTY_OUT} = 0 ] && [ $(( pct / 25 )) != "${last}" ]; then last=$(( pct / 25 )); echo "  ... ${label}: ${kind%status} ${pct}%" >&2; fi
  done < "${fifo}"
  wait "${pid}" || rc=$?
  trap - INT TERM; rm -f "${fifo}"
  [ ${rc} = 0 ] || _fail "${label}" "${rc}"
  _done "${label}" "${t0}"
}
fetch() {  # fetch "<label>" <url> <file>: a download with a progress bar
  local label="$1" url="$2" out="$3"
  if [ ${TTY_OUT} = 1 ]; then
    echo "  ${label}" >&2
    curl -fL --progress-bar --retry 3 -o "${out}" "${url}" || die "Could not download ${url}"
  else
    curl -fsSL --retry 3 -o "${out}" "${url}" || die "Could not download ${url}"
  fi
}
wait_until() { # wait_until "<label>" <seconds> command...: retry every 3s up to <seconds>, showing the wait; 0 = ready
  local label="$1" limit="$2" t0=${SECONDS} i=0 s='|/-\' last=0; shift 2
  [ ${TTY_OUT} = 1 ] || echo "  ... ${label}" >&2
  while [ $(( SECONDS - t0 )) -lt "${limit}" ]; do
    if "$@" >/dev/null 2>&1; then [ ${TTY_OUT} = 1 ] && _line "" && printf '\r' >&2; return 0; fi
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
      if [ ${TTY_OUT} = 1 ]; then _line "  ${s:i++%4:1} ${label}  ($(( SECONDS - t0 ))s)"
      elif [ $(( SECONDS - last )) -ge 30 ]; then last=${SECONDS}; echo "  ... still waiting: ${label} ($(( SECONDS - t0 ))s)" >&2; fi
      sleep 0.25
    done
  done
  [ ${TTY_OUT} = 1 ] && _line "" && printf '\r' >&2
  return 1
}

mesh() { sudo -u "${MESH_USER}" -H bash -c "cd ${MESH_DIR} && node node_modules/meshcentral $*" < /dev/null; }
mesh_listening() { ss -ltnH "sport = :${MESH_PORT}" | grep -q .; }
web_up() { [ "$(curl -k -s -o /dev/null -w "%{http_code}" --max-time 5 https://127.0.0.1/ || true)" = 200 ]; }
save_login() { # flushed to the disk at once: a server powered off right after the install kept an empty file
  ( umask 077; cat > "${CRED_FILE}" <<CRED
MeshCentral ${MESH_VER} - installed $(date -u +'%Y-%m-%d %H:%M UTC')
Web:        https://${MESH_NAME}
User:       ${MESH_ADMIN}
Password:   ${ADMIN_PASS}
Database:   PostgreSQL ${DB_NAME} / user ${DB_USER} / password ${DB_PASS}
CRED
  )
  chmod 600 "${CRED_FILE}"; sync
}
print_login() { # print_login "<first line>"
  cat <<SUMMARY

======================================================================
 $1

  Version:        ${MESH_VER}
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
}

# Already installed: print the server information and the login. The administrator password is changed only when
# the saved login is missing or empty (MeshCentral keeps only a hash, so the old one cannot be read back).
if [ -f "${MESH_DIR}/meshcentral-data/config.json" ] && systemctl is-active --quiet meshcentral 2>/dev/null; then
  log "MeshCentral is already installed on this server"
  conf() { node -p "JSON.parse(require('fs').readFileSync('${MESH_DIR}/meshcentral-data/config.json','utf8')).settings.$1"; }
  saved() { sed -nE "s/^$1:[[:space:]]+//p" "${CRED_FILE}" 2>/dev/null | head -1 || true; }
  MESH_VER="$(node -p "require('${MESH_DIR}/node_modules/meshcentral/package.json').version")"
  MESH_NAME="$(conf cert)"; DB_PASS="$(conf postgres.password)"
  ADMIN_PASS="$(saved Password)"
  if [ -n "${ADMIN_PASS}" ]; then
    MESH_ADMIN="$(saved User)"
  else
    warn "The saved login (${CRED_FILE}) is missing or empty: setting a new password for \"${MESH_ADMIN}\"."
    ADMIN_PASS="$(rand 16)"
    systemctl stop meshcentral      # account commands need the server stopped
    out="$(mesh "--resetaccount ${MESH_ADMIN} --pass '${ADMIN_PASS}'" 2>&1 || true)"
    systemctl start meshcentral
    grep -q '^Done' <<<"${out}" || die "Could not set a new password for \"${MESH_ADMIN}\": $(tail -1 <<<"${out}")  Another administrator name? Run again with MESH_ADMIN=<name>."
    save_login
    wait_until "Waiting for the web page" 180 web_up || warn "The web page did not answer yet. Check: systemctl status meshcentral nginx"
  fi
  print_login "MeshCentral is installed and running."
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
step "Updating the package lists" apt-get update -q
apt_step "PostgreSQL, nginx" install curl ca-certificates gnupg openssl postgresql nginx
node_ok() { command -v node >/dev/null && [ "$(printf '%s\n' "${NODE_MIN}" "$(node -v | tr -d v)" | sort -V | head -1)" = "${NODE_MIN}" ]; }
if ! node_ok; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q nodejs npm >> "${LOG}" 2>&1 &
  _watch $! "Node.js from Ubuntu" "${SECONDS}"; wait $! || true
fi
if ! node_ok; then
  echo "Ubuntu's Node.js is older than ${NODE_MIN}: adding the NodeSource Node.js 22 repository"
  nodesource() { curl -fsSL https://deb.nodesource.com/setup_22.x | bash -; }
  step "Adding the NodeSource repository" nodesource
  apt_step "Node.js 22" install nodejs
fi
node_ok || die "Node.js ${NODE_MIN} or newer is needed; found $(node -v 2>/dev/null || echo none)."
command -v npm >/dev/null || apt_step "npm" install npm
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
step "Downloading MeshCentral (npm)" sudo -u "${MESH_USER}" -H npm install --no-audit --no-fund --loglevel=http meshcentral pg@8.16.3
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
wait_until "First start: creating the tables and downloading the agents" 180 mesh_listening || true
ss -ltnH "sport = :${MESH_PORT}" | grep -q . || { journalctl -u meshcentral -n 30 --no-pager; die "MeshCentral did not start."; }
systemctl stop meshcentral
mesh "--createaccount ${MESH_ADMIN} --pass '${ADMIN_PASS}' --email ${MESH_ADMIN}@localhost" | tail -2
mesh "--adminaccount ${MESH_ADMIN}" | tail -2
systemctl enable --now meshcentral >/dev/null 2>&1

if wait_until "Waiting for the web page" 180 web_up; then echo "nginx -> MeshCentral: OK"
else warn "MeshCentral did not answer through nginx yet. Check: systemctl status meshcentral nginx"; fi

save_login
print_login "MeshCentral is installed and running."
