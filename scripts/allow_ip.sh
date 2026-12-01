#!/usr/bin/env bash
# Lets one more IPv4 address reach the demo UI (port 8000), for example from another network or device.
#   ./scripts/allow_ip.sh              adds this machine's current public IP
#   ./scripts/allow_ip.sh 203.0.113.7  adds that IP
#   ./scripts/allow_ip.sh --list       shows who can reach the UI
# SSH stays limited to the IP that ran deploy.sh.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
FW_ID=$(doctl compute firewall list --format ID,Name --no-header | awk -v n="$FIREWALL" '$2==n{print $1}')
[ -n "$FW_ID" ] || fail "firewall $FIREWALL not found: run ./scripts/deploy.sh first"
if [ "${1:-}" = "--list" ]; then
  echo "Addresses that can open the demo UI (port 8000):"
  doctl compute firewall get "$FW_ID" --format InboundRules --no-header | tr ' ' '\n' | grep 'ports:8000' | sed 's/.*address:/  /'
  exit 0
fi
IP="${1:-$(curl -fsS https://api.ipify.org)}"
[[ "$IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail "not an IPv4 address: $IP"
say "adding a firewall rule so $IP can open the demo UI (port 8000 only; SSH is unchanged)"
doctl compute firewall add-rules "$FW_ID" --inbound-rules "protocol:tcp,ports:8000,address:$IP/32"
ok "UI reachable from $IP: http://$(droplet_ip public):8000 (user demo, password UI_PASSWORD in .env)"
