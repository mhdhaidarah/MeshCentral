# Install MeshCentral

## Option A One Command Install
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/MeshCentral/main/install-meshcentral.sh | sudo bash
```
At the end it prints the web address, the administrator user and its password, and saves them to `/root/meshcentral-credentials.txt`.

### Show the login again
```bash
sudo cat /root/meshcentral-credentials.txt
```

Or run the installer again: it prints the server information and the login. If the saved file was lost, it sets a new administrator password and prints it.

### Install with a DNS name (recommended when agents connect over the internet)
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/MeshCentral/main/install-meshcentral.sh | sudo MESH_NAME=mesh.example.com bash
```

## Option B Manual Install

### Update
```bash
sudo apt update
sudo apt install -y curl openssl postgresql nginx nodejs npm
node -v
```
MeshCentral needs Node.js 22.21 or newer. If `node -v` shows an older version (Ubuntu 22.04 / 24.04):
```bash
curl -fsSL https://deb.nodesource.com/setup_22.x | sudo bash -
sudo apt install -y nodejs
```

### Create Database with user
```bash
sudo -u postgres psql
```
### Inside PSQL
```bash
CREATE USER meshcentral WITH PASSWORD 'ChangeThisDbPassword';
CREATE DATABASE meshcentral OWNER meshcentral;
\q
```

### Test Postgres
```bash
psql --username meshcentral --password --host localhost meshcentral
```

### Install MeshCentral
```bash
sudo useradd --system --home-dir /opt/meshcentral --shell /usr/sbin/nologin meshcentral
sudo install -d -o meshcentral -g meshcentral /opt/meshcentral /opt/meshcentral/meshcentral-data
cd /opt/meshcentral
sudo -u meshcentral -H npm install meshcentral pg@8.16.3
```

### Config file
```bash
sudo -u meshcentral nano /opt/meshcentral/meshcentral-data/config.json
```
### Final file config.json
Replace `192.168.1.20` with your server's IP or DNS name, and the database password with yours.
```json
{
  "settings": {
    "cert": "192.168.1.20",
    "port": 4430,
    "portBind": "127.0.0.1",
    "aliasPort": 443,
    "redirPort": 0,
    "tlsOffload": "127.0.0.1",
    "trustedProxy": "127.0.0.1",
    "selfUpdate": false,
    "postgres": {
      "host": "127.0.0.1",
      "port": "5432",
      "user": "meshcentral",
      "password": "ChangeThisDbPassword",
      "database": "meshcentral"
    }
  },
  "domains": {
    "": {
      "title": "MeshCentral",
      "newAccounts": false,
      "allowedOrigin": ["192.168.1.20"],
      "certUrl": "https://127.0.0.1:443/"
    }
  }
}
```
`newAccounts: false` stops strangers from signing up: only the administrator creates accounts.
`allowedOrigin` lists every name or IP the web page is opened with; any other one shows "Invalid origin".

### Certificate for nginx (self-signed; replace with a real one later)
```bash
sudo install -d -m 700 /etc/nginx/ssl
sudo openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj "/CN=192.168.1.20" \
  -addext "subjectAltName=IP:192.168.1.20" \
  -keyout /etc/nginx/ssl/meshcentral-key.pem -out /etc/nginx/ssl/meshcentral.pem
```

### nginx site
```bash
sudo rm -f /etc/nginx/sites-enabled/default
sudo nano /etc/nginx/sites-available/meshcentral
```
```nginx
server {
    listen 80 default_server;
    server_name _;
    return 301 https://$host$request_uri;
}
server {
    listen 443 ssl default_server;
    server_name _;
    ssl_certificate     /etc/nginx/ssl/meshcentral.pem;
    ssl_certificate_key /etc/nginx/ssl/meshcentral-key.pem;
    client_max_body_size 500m;
    proxy_send_timeout 330s;
    proxy_read_timeout 330s;
    location / {
        proxy_pass http://127.0.0.1:4430;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $http_host;
        proxy_set_header X-Forwarded-Host $http_host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
```
```bash
sudo ln -s /etc/nginx/sites-available/meshcentral /etc/nginx/sites-enabled/meshcentral
sudo nginx -t && sudo systemctl reload nginx
```

### Run MeshCentral as a service
```bash
sudo nano /etc/systemd/system/meshcentral.service
```
```ini
[Unit]
Description=MeshCentral server
After=network-online.target postgresql.service
Requires=postgresql.service

[Service]
User=meshcentral
Group=meshcentral
WorkingDirectory=/opt/meshcentral
ExecStart=/usr/bin/node /opt/meshcentral/node_modules/meshcentral
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
```
```bash
sudo systemctl daemon-reload
sudo systemctl enable --now meshcentral
```
The first start takes a minute: it creates the database tables and downloads the agents.

### Create the administrator
The account commands run with the service stopped:
```bash
sudo systemctl stop meshcentral
cd /opt/meshcentral
sudo -u meshcentral node node_modules/meshcentral --createaccount admin --pass 'ChangeThisPassword1' --email admin@localhost
sudo -u meshcentral node node_modules/meshcentral --adminaccount admin
sudo systemctl start meshcentral
```

## First Login
### Access using https://<server_ip>
```
User:     admin
Password: (the one you set, or the one the installer printed)
```
The browser warns about the certificate the first time: it is self-signed. Choose **Advanced** -> **Proceed**.

## Add a domain later (Cloudflare Tunnel or DNS)
MeshCentral opens only under the names it knows; a new one shows **"Invalid origin in HTTP request"**. Add the name:
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/MeshCentral/main/add-meshcentral-name.sh | sudo bash -s mesh.example.com
```
Several at once (a domain and a public IP behind NAT):
```bash
curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/MeshCentral/main/add-meshcentral-name.sh | sudo bash -s mesh.example.com 203.0.113.10
```

**Cloudflare Tunnel:** in the tunnel's Public Hostname, set the service to `https://localhost:443` and turn on **No TLS Verify** (TLS settings), then add the name with the command above.

**Agents behind Cloudflare:** agents check the server's certificate, and behind Cloudflare they see Cloudflare's. In `/opt/meshcentral/meshcentral-data/config.json`, under `"settings"`, set:
```json
"cert": "mesh.example.com",
"ignoreAgentHashCheck": true,
```
then `sudo systemctl restart meshcentral` and download the agent installers again from the web page.

## Firewall ports
| Port | Used for |
|---|---|
| 443/TCP | Web and agents (through nginx) |
| 80/TCP | Redirects to https |

```bash
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
```

## Reset a password
```bash
sudo systemctl stop meshcentral
cd /opt/meshcentral
sudo -u meshcentral node node_modules/meshcentral --resetaccount admin --pass 'NewPassword1'
sudo systemctl start meshcentral
```

## Backup
Back up the database and the data folders:
```bash
sudo -u postgres pg_dump -Fc meshcentral > meshcentral-$(date +%F).dump
sudo tar czf meshcentral-files-$(date +%F).tar.gz -C /opt/meshcentral meshcentral-data meshcentral-files
```

Official documentation: https://docs.meshcentral.com/
