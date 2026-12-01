#!/usr/bin/env bash
# Read-only checks before deploy.sh. Creates nothing. Exits non-zero if anything required is missing.
set -uo pipefail
source "$(dirname "$0")/lib.sh"
fail=0
bad() { printf '  %sFAIL%s  %s\n' "$_R" "$_N" "$1"; fail=1; }   # like fail(), but keeps checking
pass() { printf '  %sok%s    %s\n' "$_G" "$_N" "$1"; }
banner "Preflight checks (read-only, creates nothing)" \
  "Confirms this machine and your DigitalOcean account have what deploy.sh needs."

echo; echo "Local tools"
for t in doctl psql python3 ssh scp curl openssl; do
  command -v "$t" >/dev/null && pass "$t" || bad "$t not found (psql: brew install libpq, or apt install postgresql-client)"
done
doctl harness-runtime --help >/dev/null 2>&1 && pass "doctl has harness-runtime ($(doctl version | head -1))" \
  || bad "doctl has no harness-runtime command: upgrade doctl"

echo; echo ".env"
for v in DB_SIZE SSH_KEY_ID; do [ -n "${!v:-}" ] && pass "$v set" || bad "$v is empty"; done
pass "ACTOR_ID = $ACTOR_ID $( grep -q '^ACTOR_ID=.' .env && echo '(from .env)' || echo '(derived from your account email)')"

echo; echo "DigitalOcean account and token"
doctl account get >/dev/null 2>&1 && pass "token is valid" || { bad "token rejected by doctl account get"; exit 1; }
[ -n "${SSH_KEY_ID:-}" ] && { doctl compute ssh-key get "$SSH_KEY_ID" >/dev/null 2>&1 && pass "SSH key $SSH_KEY_ID exists" || bad "SSH key $SSH_KEY_ID not found (doctl compute ssh-key list)"; }
code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $DIGITALOCEAN_TOKEN" "$API/v2/action-gateway/mcp-servers")
[ "$code" = 200 ] && pass "Action Gateway API reachable" || bad "Action Gateway API returned HTTP $code (team access or token scope)"
doctl harness-runtime list >/dev/null 2>&1 && pass "Harness Runtime API reachable" || bad "doctl harness-runtime list failed (team access or token scope)"
doctl databases options regions --engine pg 2>/dev/null | grep -qw "$REGION" && pass "Managed PostgreSQL offered in $REGION" \
  || warn "could not confirm Managed PostgreSQL in $REGION"
doctl databases options slugs --engine pg 2>/dev/null | grep -qw "${DB_SIZE:-none}" && pass "DB_SIZE $DB_SIZE is a known slug" \
  || warn "DB_SIZE ${DB_SIZE:-} not in the slug list (ric1 needs a Premium Intel slug such as db-intel-1vcpu-1gb)"

echo; echo "Cannot be checked read-only (confirm these yourself)"
warn "VPC access and private discovery enabled for Action Gateway in $REGION (ask DigitalOcean Support)"
warn "token can create VPCs, databases, Droplets and firewalls, and write Action Gateway resources"
warn "funds in a Harness Runtime balance"

if [ "$fail" = 0 ]; then printf '\n%sPreflight passed.%s Next: ./scripts/deploy.sh\n' "$_B$_G" "$_N"
else printf '\n%sPreflight FAILED.%s Fix the FAIL items above, then run it again.\n' "$_B$_R" "$_N"; fi
exit "$fail"
