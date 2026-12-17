#!/usr/bin/env bash
# Let MeshCentral's web page open under another name: a domain (Cloudflare tunnel, DNS) or another IP.
#   curl -fsSL https://raw.githubusercontent.com/mhdhaidarah/MeshCentral/main/add-meshcentral-name.sh | sudo bash -s mesh.example.com
# Several at once: ... | sudo bash -s mesh.example.com 203.0.113.10
set -euo pipefail
CONF=/opt/meshcentral/meshcentral-data/config.json
[ "$(id -u)" -eq 0 ] || { echo "Please run as root (sudo)." >&2; exit 1; }
[ $# -ge 1 ] || { echo "Usage: add-meshcentral-name.sh <name-or-ip> [more ...]" >&2; exit 1; }
[ -f "${CONF}" ] || { echo "MeshCentral is not installed here (${CONF} not found)." >&2; exit 1; }
cp -p "${CONF}" "${CONF}.bak-$(date +%Y%m%d%H%M%S)"
python3 - "${CONF}" "$@" <<'PY'
import json, re, sys
path, names = sys.argv[1], sys.argv[2:]
for n in names:
    if not re.fullmatch(r"[A-Za-z0-9.-]+", n):
        sys.exit(f"Not a host name or IP: {n!r} (no https://, no port, no path)")
c = json.load(open(path))
d = c.setdefault("domains", {}).setdefault("", {})
cur = d.get("allowedOrigin")
cur = cur if isinstance(cur, list) else ([] if cur in (None, False) else [cur] if isinstance(cur, str) else [])
for n in names:
    if n.lower() not in [x.lower() for x in cur]:
        cur.append(n)
d["allowedOrigin"] = cur
json.dump(c, open(path, "w"), indent=2)
print("MeshCentral web page now opens as:", ", ".join(cur))
PY
systemctl restart meshcentral
echo "MeshCentral restarted."
