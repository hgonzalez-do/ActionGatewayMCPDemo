#!/usr/bin/env bash
# Deletes everything deploy.sh created, plus this demo's Harness Runtime session and Agent Configs.
# Shows what it found and asks first; pass --yes to skip the prompt. Safe to re-run: it only deletes what is left.
set -uo pipefail
STEPS_TOTAL=5
source "$(dirname "$0")/lib.sh"
AUTH=(-H "Authorization: Bearer $DIGITALOCEAN_TOKEN")

# ---- Inventory: find everything first so the prompt says exactly what will be deleted. ----
CONFIG_IDS=$(doctl harness-runtime config list -o json 2>/dev/null | python3 -c 'import sys,json
n=sys.argv[1]
try:
    d=json.load(sys.stdin); d=d.get("configs",d) if isinstance(d,dict) else d
    [print(c["id"]) for c in d if c.get("name")==n or str(c.get("name","")).startswith(n+"-")]
except Exception: pass' "$SESSION_NAME")
CONN_IDS=$(curl -fsS "${AUTH[@]}" "$API/v2/action-gateway/connections?provider=$PROVIDER" 2>/dev/null | python3 -c 'import sys,json
try: [print(c["id"]) for c in json.load(sys.stdin).get("connections",[]) if c.get("provider")==sys.argv[1]]
except Exception: pass' "$PROVIDER")
HAS_PROVIDER=$(curl -fsS -o /dev/null -w '%{http_code}' "${AUTH[@]}" "$API/v2/action-gateway/mcp-servers/$PROVIDER" 2>/dev/null)
DROPLET_ID=$(doctl compute droplet list --format ID,Name --no-header | awk -v n="$DROPLET" '$2==n{print $1}')
DB_ID=$(doctl databases list --format ID,Name --no-header | awk -v n="$DB_NAME" '$2==n{print $1}')
FW_ID=$(doctl compute firewall list --format ID,Name --no-header | awk -v n="$FIREWALL" '$2==n{print $1}')
# Only delete a firewall that deploy.sh created. One that already existed (e.g. from an earlier run, or someone
# else's) is left alone.
FW_KEEP=""; if [ -n "$FW_ID" ] && [ ! -f state/fw_created ]; then FW_KEEP="$FW_ID"; FW_ID=""; fi
VPC_ID=$(cat state/vpc_created 2>/dev/null || true)
n_conf=$(printf '%s' "$CONFIG_IDS" | grep -c . || true); n_conn=$(printf '%s' "$CONN_IDS" | grep -c . || true)
have() { [ -n "$1" ] && [ "$1" != 0 ] && echo "yes" || echo "-"; }
session_exists && HAS_SESSION=yes || HAS_SESSION=-

banner "Tearing down the Action Gateway + Harness Runtime database demo" \
  "This deletes the demo's resources and stops their billing. The database and its tickets are not recoverable." \
  "" \
  "Found in your account:" \
  "  Harness Runtime session  $SESSION_NAME: $HAS_SESSION   Agent Configs: $n_conf" \
  "  Action Gateway           provider $PROVIDER: $( [ "$HAS_PROVIDER" = 200 ] && echo yes || echo -)   connections: $n_conn" \
  "  Droplet                  $DROPLET: $(have "$DROPLET_ID")" \
  "  Database                 $DB_NAME: $(have "$DB_ID")" \
  "  Firewall                 $FIREWALL: $(have "$FW_ID")$( [ -n "$FW_KEEP" ] && echo " (exists but not created by deploy.sh: left alone)")" \
  "  VPC                      $( [ -n "$VPC_ID" ] && echo "$VPC_NAME ($VPC_ID), created by deploy.sh" || echo "none created by deploy.sh (a reused VPC is left alone)")"
if [ "${1:-}" != "--yes" ]; then
  echo; read -r -p "Delete all of the above? Type 'yes': " ans
  [ "$ans" = "yes" ] || { echo "Aborted. Nothing was deleted."; exit 1; }
fi

# ---------------------------------------------------------------------------------------------------------
step "Agent session and Agent Configs" \
  "Stops the agent's sandbox. Each 'doctl harness-runtime create' also saved an Agent Config ($SESSION_NAME-<hash>)" \
  "that holds the minted inference key, so those are deleted too."
if [ "$HAS_SESSION" = yes ]; then doctl harness-runtime remove "$SESSION_NAME" >/dev/null && ok "removed session $SESSION_NAME"; sleep 5
else say "no session named $SESSION_NAME"; fi
for id in $CONFIG_IDS; do
  doctl harness-runtime config delete "$id" >/dev/null 2>&1 && ok "deleted Agent Config $id" \
    || warn "could not delete Agent Config $id (a session started from it may still be running)"
done
[ "$n_conf" = 0 ] && say "no Agent Configs for $SESSION_NAME"

# ---------------------------------------------------------------------------------------------------------
step "Action Gateway registration" \
  "Removes the private connection and the custom tool provider '$PROVIDER', so nothing can reach the MCP server."
for c in $CONN_IDS; do
  curl -fsS -o /dev/null -X DELETE "${AUTH[@]}" "$API/v2/action-gateway/connections/$c" && ok "deleted connection $c"
done
if [ "$HAS_PROVIDER" = 200 ]; then
  curl -fsS -o /dev/null -X DELETE "${AUTH[@]}" "$API/v2/action-gateway/mcp-servers/$PROVIDER" && ok "deleted tool provider $PROVIDER"
else say "no tool provider $PROVIDER"; fi

# ---------------------------------------------------------------------------------------------------------
step "Droplet, database and firewall" \
  "These stop billing as soon as they are deleted. DigitalOcean finishes removing them in the background."
[ -n "$DROPLET_ID" ] && doctl compute droplet delete "$DROPLET_ID" --force && ok "deleting Droplet $DROPLET"
[ -n "$DB_ID" ] && doctl databases delete "$DB_ID" --force && ok "deleting database $DB_NAME (with all tickets)"
[ -n "$FW_ID" ] && doctl compute firewall delete "$FW_ID" --force && rm -f state/fw_created && ok "deleted firewall $FIREWALL"
[ -n "$FW_KEEP" ] && say "left firewall $FIREWALL alone: deploy.sh did not create it (remove it yourself if it is unused)"
[ -z "$DROPLET_ID$DB_ID$FW_ID" ] && say "none left"

# ---------------------------------------------------------------------------------------------------------
# The generated SSH key (only if deploy.sh created it) and the project that grouped the assets. Done before the VPC,
# which can stay locked for many minutes and must not hold these up.
if [ -f state/ssh_key_created ]; then
  doctl compute ssh-key delete "$(cat state/ssh_key_created)" --force >/dev/null 2>&1 && ok "deleted SSH key $SSH_KEY_NAME"
  rm -f state/ssh_key_created "$SSH_KEY_FILE" "$SSH_KEY_FILE.pub"
fi
PROJECT_ID=$(doctl projects list --format ID,Name --no-header | awk -v n="$PROJECT_NAME" '$2==n{print $1}')
if [ -n "$PROJECT_ID" ]; then
  doctl projects delete "$PROJECT_ID" --force >/dev/null 2>&1 && ok "deleted project $PROJECT_NAME" \
    || warn "project $PROJECT_NAME is not empty yet (its database may still be deleting); re-run this script in a few minutes"
fi

# ---------------------------------------------------------------------------------------------------------
step "Private network (VPC)" \
  "A VPC can only be deleted once nothing is attached. It can stay locked for several minutes (in testing, over" \
  "15) after the Droplet and database are gone, so this retries for up to 10 minutes."
VPC_INFO=$( [ -n "$VPC_ID" ] && doctl vpcs list -o json 2>/dev/null | python3 -c 'import sys,json
vid,reg=sys.argv[1],sys.argv[2]
try:
    vs=[v for v in json.load(sys.stdin) if v.get("region")==reg]
    me=[v for v in vs if v["id"]==vid]
    print("gone" if not me else "default" if me[0].get("default") else "only" if len(vs)==1 else "ok")
except Exception: print("ok")' "$VPC_ID" "$REGION")
if [ "$VPC_INFO" = gone ]; then rm -f state/vpc_created; ok "VPC $VPC_ID is already gone"; VPC_ID=""
elif [ "$VPC_INFO" = default ] || [ "$VPC_INFO" = only ]; then
  # DigitalOcean does not delete a region's default VPC. A VPC costs nothing, so leaving it is harmless.
  warn "VPC $VPC_NAME is the $( [ "$VPC_INFO" = default ] && echo "default" || echo "only") VPC in $REGION, which DigitalOcean will not delete. It is empty and costs nothing; it is left in place."
  rm -f state/vpc_created; VPC_ID=""
fi
if [ -n "$VPC_ID" ]; then
  deleted=0
  for i in $(seq 1 40); do
    if doctl vpcs delete "$VPC_ID" --force >/dev/null 2>&1; then deleted=1; break; fi
    [ $((i % 4)) = 1 ] && say "VPC still in use, waiting ($(elapsed) so far)"
    sleep 15
  done
  if [ "$deleted" = 1 ]; then rm -f state/vpc_created; ok "deleted VPC $VPC_ID"
  else warn "VPC $VPC_ID is still locked. It costs nothing; run ./scripts/teardown.sh again later to delete it."; fi
else say "no VPC created by deploy.sh"; fi

# ---------------------------------------------------------------------------------------------------------
# ---------------------------------------------------------------------------------------------------------
step "Check for leftovers" "Lists anything from the demo that still exists."
left=""
doctl compute droplet list --format Name --no-header | grep -qx "$DROPLET" && left="$left Droplet"
doctl databases list --format Name --no-header | grep -qx "$DB_NAME" && left="$left database"
[ -f state/fw_created ] && doctl compute firewall list --format Name --no-header | grep -qx "$FIREWALL" && left="$left firewall"
session_exists && left="$left session"
[ -f state/vpc_created ] && left="$left VPC"
doctl projects list --format Name --no-header | grep -qx "$PROJECT_NAME" && left="$left project"
if [ -z "$left" ]; then rm -f state/demo_name state/known_hosts; ok "nothing left. The next deploy.sh will pick a new demo name."
else warn "still present:$left (deletes may still be finishing; re-run this script in a few minutes)"; fi
printf '\n%sTeardown finished in %s.%s\n' "$_B" "$(elapsed)" "$_N"
