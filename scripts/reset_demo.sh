#!/usr/bin/env bash
# Puts every demo ticket back to its seeded state (open, not escalated, no note, no duplicate link).
# Handy between demo runs. Uses the MCP service's own database role on the Droplet.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
IP=$(droplet_ip public)
[ -n "$IP" ] || fail "Droplet $DROPLET not found: run ./scripts/deploy.sh first"
say "resetting tickets: status open, not escalated, no reviewer note, no duplicate link (runs on the Droplet as mcp_svc)"
OUT=$(rssh -o BatchMode=yes "root@$IP" 'set -a; . /etc/ag-mcp/env; set +a; sudo -u agmcp DATABASE_URL="$DATABASE_URL" /opt/ag-mcp/venv/bin/python -' < scripts/remote/reset_tickets.py)
ok "$OUT. The demo data is back to its starting state."
