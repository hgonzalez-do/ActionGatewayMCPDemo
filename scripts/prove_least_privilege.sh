#!/usr/bin/env bash
# Demo step "the database enforces it again": connects as the MCP service's own role (mcp_svc) on the Droplet
# and tries operations it must not be allowed to do. Every attempt is rolled back, so nothing changes.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
IP=$(droplet_ip public)
[ -n "$IP" ] || fail "Droplet $DROPLET not found: run ./scripts/deploy.sh first"
banner "Database least-privilege check" \
  "Connects as mcp_svc, the only database login the MCP server has, and tries five things it must not be able to do." \
  "Every attempt is rolled back, so nothing changes even if one were allowed."
ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$IP" true 2>/dev/null \
  || fail "cannot SSH to root@$IP: load the SSH key you gave deploy.sh (ssh-add <keyfile>) and check your IP is allowed (./scripts/allow_ip.sh)"
OUT=$(ssh -o BatchMode=yes "root@$IP" 'set -a; . /etc/ag-mcp/env; set +a; sudo -u agmcp DATABASE_URL="$DATABASE_URL" /opt/ag-mcp/venv/bin/python -' \
  < scripts/remote/prove_least_privilege.py) || { printf '%s\n' "$OUT"; fail "the database allowed an operation it should refuse (see ALLOWED above)"; }
printf '%s\n' "$OUT"
case "$OUT" in *"were refused by the database"*) ok "the database enforces least privilege on its own";;
  *) fail "the check produced no result: is scripts/remote/prove_least_privilege.py intact?";; esac
