#!/usr/bin/env bash
# Read-only checks before deploy.sh. Creates nothing. Exits non-zero if anything required is missing.
set -uo pipefail
LIB_CREATE_NAME=1   # preflight may pick the demo name (saved in state/demo_name; deploy.sh reuses it)
source "$(dirname "$0")/lib.sh"
fail=0
bad() { printf '  %sFAIL%s  %s\n' "$_R" "$_N" "$1"; fail=1; }   # like fail(), but keeps checking
pass() { printf '  %sok%s    %s\n' "$_G" "$_N" "$1"; }
banner "Preflight checks (read-only, creates nothing)" \
  "Confirms this machine and your DigitalOcean account have what deploy.sh needs."

echo; echo "Local tools"
for t in doctl psql python3 ssh scp ssh-keygen curl openssl; do
  command -v "$t" >/dev/null && pass "$t" || bad "$t not found (psql: brew install libpq, or apt install postgresql-client)"
done
doctl harness-runtime --help >/dev/null 2>&1 && pass "doctl has harness-runtime ($(doctl version | head -1))" \
  || bad "doctl has no harness-runtime command: upgrade doctl"

echo; echo ".env"
pass "DB_SIZE = $DB_SIZE"
pass "demo name = $DEMO_NAME (every asset is named from it; saved in state/demo_name)"
pass "ACTOR_ID = $ACTOR_ID $( grep -q '^ACTOR_ID=.' .env && echo '(from .env)' || echo '(derived from your account email)')"

echo; echo "DigitalOcean account and token"
doctl account get >/dev/null 2>&1 && pass "token is valid" || { bad "token rejected by doctl account get"; exit 1; }
[ -n "${SSH_KEY_ID:-}" ] && { doctl compute ssh-key get "$SSH_KEY_ID" >/dev/null 2>&1 && pass "SSH key $SSH_KEY_ID exists" || bad "SSH key $SSH_KEY_ID not found (doctl compute ssh-key list)"; }
# deploy.sh runs plain `ssh root@droplet`, so the matching PRIVATE key must be usable from this machine
# (in ssh-agent or a default key file such as ~/.ssh/id_ed25519). The account only proves the public key exists.
if [ -z "${SSH_KEY_ID:-}" ]; then
  pass "no SSH_KEY_ID set: deploy.sh will generate a key pair named $SSH_KEY_NAME and upload it to your account"
else
  FP=$(doctl compute ssh-key get "$SSH_KEY_ID" --format FingerPrint --no-header 2>/dev/null | tr -d ' ')
  LOCAL_FPS=$( { ssh-add -l -E md5 2>/dev/null; for k in ~/.ssh/id_* ; do case "$k" in *.pub) ;; *) [ -f "$k.pub" ] && ssh-keygen -E md5 -lf "$k.pub" 2>/dev/null;; esac; done; } | sed -n 's/.*MD5:\([0-9a-f:]*\).*/\1/p')
  if [ -n "$FP" ] && printf '%s\n' "$LOCAL_FPS" | grep -qx "$FP"; then pass "private key for SSH key $SSH_KEY_ID is available to ssh (agent or default key file)"
  else bad "no usable private key for SSH key $SSH_KEY_ID ($FP): load it with ssh-add <keyfile>, or pick the key you hold in SSH_KEY_ID"; fi
fi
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
