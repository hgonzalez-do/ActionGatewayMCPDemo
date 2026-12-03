#!/usr/bin/env bash
# Builds the whole demo in ric1: VPC, Managed PostgreSQL, a Droplet running the MCP server and demo UI,
# firewalls, and the Action Gateway registration. CREATES BILLABLE RESOURCES (about $33/month while running).
# Safe to re-run: every step reuses what already exists. Secrets are never printed or written to .env.
set -eEuo pipefail
STEPS_TOTAL=10
LIB_CREATE_NAME=1   # pick a unique demo name on the first run
source "$(dirname "$0")/lib.sh"   # loads .env, names, ACTOR_ID and the output helpers
# Never exit silently: name the failing line and command. BASH_COMMAND is the unexpanded source text,
# so it shows variable names such as $DOADMIN_DATABASE_URL, never their values.
trap 'rc=$?; printf "\n  %sFAIL%s  deploy.sh stopped at line %s (exit %s): %s\n        Safe to re-run: ./scripts/deploy.sh picks up where it stopped.\n" "$_R" "$_N" "$LINENO" "$rc" "$BASH_COMMAND" >&2' ERR

banner "Deploying the Action Gateway + Harness Runtime database demo" \
  "Region $REGION. Takes about 10 minutes on a first run (mostly the database), about 2 minutes on a re-run." \
  "Creates billable resources (about \$33/month while running). Remove them with ./scripts/teardown.sh."

# ---------------------------------------------------------------------------------------------------------
step "Preflight checks" \
  "Confirms tools, token, team access and .env before creating anything, so a problem fails now, not in minute 8."
"$(dirname "$0")/preflight.sh" >/dev/null || fail "preflight failed: run ./scripts/preflight.sh to see which check"
ok "tools, token and access look good (actor ID: $ACTOR_ID)"
say "demo name: $DEMO_NAME. Every asset below is named from it, and teardown removes only assets carrying it."

# ---------------------------------------------------------------------------------------------------------
step "SSH key" \
  "Generates a key pair just for this demo and uploads the public half to your account, so the Droplet can be" \
  "configured over SSH from any machine. The private key stays in state/ (git-ignored). Set SSH_KEY_ID in .env to use a key you already hold instead."
if [ -n "${SSH_KEY_ID:-}" ]; then reused "SSH key $SSH_KEY_ID (SSH_KEY_ID set in .env; teardown will leave it alone)"
else
  if [ ! -f "$SSH_KEY_FILE" ]; then ssh-keygen -q -t ed25519 -N '' -C "$SSH_KEY_NAME" -f "$SSH_KEY_FILE"; chmod 600 "$SSH_KEY_FILE"; fi
  SSH_KEY_ID=$(doctl compute ssh-key list --format ID,Name --no-header | awk -v n="$SSH_KEY_NAME" '$2==n{print $1}')
  if [ -n "$SSH_KEY_ID" ]; then reused "SSH key $SSH_KEY_NAME ($SSH_KEY_ID)"
  else
    SSH_KEY_ID=$(doctl compute ssh-key import "$SSH_KEY_NAME" --public-key-file "$SSH_KEY_FILE.pub" --format ID --no-header)
    echo "$SSH_KEY_ID" > state/ssh_key_created   # only when this script created it; teardown deletes only this key
    created "SSH key $SSH_KEY_NAME ($SSH_KEY_ID)"
  fi
fi

# ---------------------------------------------------------------------------------------------------------
step "DigitalOcean project" \
  "Groups the demo's Droplet and database under one project ('$PROJECT_NAME') so they are easy to find and remove."
if doctl projects list --format Name --no-header | grep -qx "$PROJECT_NAME"; then reused "project $PROJECT_NAME"
else doctl projects create --name "$PROJECT_NAME" --purpose "Demo" --environment Development >/dev/null; created "project $PROJECT_NAME"; fi
PROJECT_ID=$(doctl projects list --format ID,Name --no-header | awk -v n="$PROJECT_NAME" '$2==n{print $1}')

# ---------------------------------------------------------------------------------------------------------
step "Private network (VPC)" \
  "The database and the MCP server talk only over this private network. Action Gateway reaches the MCP server" \
  "through a private connection into it; the agent's sandbox is NOT attached to it."
if [ -n "${VPC_ID:-}" ]; then
  reused "VPC $VPC_ID (VPC_ID set in .env; teardown will leave it alone)"
else
  VPC_ID=$(doctl vpcs list --format ID,Name --no-header | awk -v n="$VPC_NAME" '$2==n{print $1}')
  if [ -n "$VPC_ID" ]; then reused "VPC $VPC_NAME ($VPC_ID)"
  else
    # No --ip-range: DigitalOcean picks a free range, so this cannot clash with a network the account already has.
    doctl vpcs create --name "$VPC_NAME" --region "$REGION" >/dev/null
    VPC_ID=$(doctl vpcs list --format ID,Name --no-header | awk -v n="$VPC_NAME" '$2==n{print $1}')
    echo "$VPC_ID" > state/vpc_created   # only when this script created it; teardown deletes only this VPC
    created "VPC $VPC_NAME ($VPC_ID)"
  fi
fi
VPC_CIDR=$(doctl vpcs get "$VPC_ID" --format IPRange --no-header)
[ "$(doctl vpcs get "$VPC_ID" --format Region --no-header)" = "$REGION" ] || fail "VPC $VPC_ID is not in $REGION"

# ---------------------------------------------------------------------------------------------------------
step "Managed PostgreSQL database" \
  "Holds the support_tickets table. A single-node cluster attached to the VPC, plus a database 'tickets_demo'" \
  "and a dedicated login 'mcp_svc' that only the MCP server will use."
DB_ID=$(doctl databases list --format ID,Name --no-header | awk -v n="$DB_NAME" '$2==n{print $1}')
if [ -n "$DB_ID" ]; then reused "database cluster $DB_NAME"
else
  say "creating database cluster $DB_NAME ($DB_SIZE). This usually takes 5 to 8 minutes; the script waits until it is online."
  # Output suppressed: the create table includes the doadmin connection URI.
  doctl databases create "$DB_NAME" --engine pg --region "$REGION" --num-nodes 1 \
    --size "${DB_SIZE:?set DB_SIZE to a valid ric1 slug}" --private-network-uuid "$VPC_ID" --tag "$TAG" --wait >/dev/null
  DB_ID=$(doctl databases list --format ID,Name --no-header | awk -v n="$DB_NAME" '$2==n{print $1}')
  created "database cluster $DB_NAME"
fi
if doctl databases db list "$DB_ID" --format Name --no-header | grep -qx tickets_demo; then reused "database tickets_demo"
else doctl databases db create "$DB_ID" tickets_demo >/dev/null; created "database tickets_demo"; fi
if doctl databases user list "$DB_ID" --format Name --no-header | grep -qx mcp_svc; then reused "database user mcp_svc"
else doctl databases user create "$DB_ID" mcp_svc >/dev/null; created "database user mcp_svc"; fi

# `databases firewalls list` has no --format flag: print "uuid type value" per rule, skipping the header row.
dbfw() { doctl databases firewalls list "$DB_ID" | awk 'NR>1{print $1, $3, $4}'; }

# Fetch credentials from DigitalOcean into shell variables only. Never printed, never written to .env.
jget() { python3 -c 'import sys,json
d=json.load(sys.stdin); d=d[0] if isinstance(d,list) else d
m={k.lower():v for k,v in d.items()}
sys.stdout.write(str(m.get(sys.argv[1].lower(),"")))' "$1"; }
# A new cluster can report "online" a little before its connection details and users are readable; retry briefly.
retry() { local i; for i in 1 2 3 4 5 6; do "$@" && return 0; sleep 10; done; "$@"; }
retry doctl databases connection "$DB_ID" -o json --show >/dev/null
retry doctl databases user get "$DB_ID" mcp_svc -o json --show >/dev/null
DOADMIN_DATABASE_URL=$(doctl databases connection "$DB_ID" -o json --show | jget uri)   # admin, used only here
: "${DOADMIN_DATABASE_URL:?could not read doadmin connection URI}"
DOADMIN_DATABASE_URL="${DOADMIN_DATABASE_URL/\/defaultdb/\/tickets_demo}"
MCP_PW=$(doctl databases user get "$DB_ID" mcp_svc -o json --show | jget password)   # goes only to the Droplet
PRIV=$(doctl databases connection "$DB_ID" --private -o json --show)
PRIV_HOST=$(printf '%s' "$PRIV" | jget host); PRIV_PORT=$(printf '%s' "$PRIV" | jget port)
: "${MCP_PW:?could not read mcp_svc password}" "${PRIV_HOST:?no private host}" "${PRIV_PORT:?no private port}"
MCP_PW_ENC=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$MCP_PW")
MCP_SVC_DATABASE_URL="postgresql://mcp_svc:${MCP_PW_ENC}@${PRIV_HOST}:${PRIV_PORT}/tickets_demo?sslmode=require"
unset MCP_PW MCP_PW_ENC PRIV
ok "read the admin and mcp_svc connection details into memory (not printed, not saved)"

# ---------------------------------------------------------------------------------------------------------
step "Table, sample data and least-privilege grants" \
  "Creates support_tickets with 31 sample tickets, then limits mcp_svc to SELECT on that table and UPDATE on four" \
  "columns. That is the second layer of control: even a compromised MCP server cannot delete or read other data."
OP_IP=$(curl -fsS https://api.ipify.org)
OP_RULE_UUID=""
if [ -n "$(dbfw)" ] && ! dbfw | grep -q "ip_addr $OP_IP\$"; then
  say "the database only trusts the Droplet; temporarily allowing this machine ($OP_IP) to apply the SQL"
  doctl databases firewalls append "$DB_ID" --rule "ip_addr:$OP_IP" >/dev/null
  OP_RULE_UUID=$(dbfw | awk -v ip="$OP_IP" '$2=="ip_addr" && $3==ip{print $1}')
  sleep 15
fi
run_sql() { # file: apply it, hide routine NOTICE lines ("already exists, skipping"), stop on any error
  local out
  if ! out=$(psql "$DOADMIN_DATABASE_URL" -q -v ON_ERROR_STOP=1 -f "$1" 2>&1); then
    printf '%s\n' "$out" | grep -v NOTICE >&2; fail "applying $1 failed"
  fi
}
run_sql db/01_schema_seed.sql
run_sql db/02_grants.sql
TICKETS=$(psql "$DOADMIN_DATABASE_URL" -At -c "select count(*) from support_tickets")
if [ -n "$OP_RULE_UUID" ]; then
  doctl databases firewalls remove "$DB_ID" --uuid "$OP_RULE_UUID" >/dev/null; ok "removed the temporary rule for $OP_IP"
fi
unset DOADMIN_DATABASE_URL
ok "schema and grants applied ($TICKETS tickets; mcp_svc: SELECT, UPDATE status/escalated/reviewer_note/duplicate_of)"

# ---------------------------------------------------------------------------------------------------------
step "Droplet and firewalls" \
  "One small Droplet in the VPC runs the MCP server (port 8080) and the demo UI (port 8000)." \
  "Firewalls: the database accepts only this Droplet; port 8080 is open to the VPC only; SSH and the UI to your IP only."
DROPLET_ID=$(doctl compute droplet list --format ID,Name --no-header | awk -v n="$DROPLET" '$2==n{print $1}')
if [ -n "$DROPLET_ID" ]; then reused "Droplet $DROPLET"
else
  say "creating Droplet $DROPLET (${DROPLET_SIZE:-s5-1vcpu-1gb-30gb}, Ubuntu 24.04). Usually about 1 minute."
  doctl compute droplet create "$DROPLET" --region "$REGION" --size "${DROPLET_SIZE:-s5-1vcpu-1gb-30gb}" \
    --image ubuntu-24-04-x64 --vpc-uuid "$VPC_ID" --tag-name "$TAG" --ssh-keys "${SSH_KEY_ID:?set SSH_KEY_ID}" --wait >/dev/null
  DROPLET_ID=$(doctl compute droplet list --format ID,Name --no-header | awk -v n="$DROPLET" '$2==n{print $1}')
  created "Droplet $DROPLET"
fi
DROPLET_PRIV_IP=$(doctl compute droplet get "$DROPLET_ID" --format PrivateIPv4 --no-header)
DROPLET_PUB_IP=$(doctl compute droplet get "$DROPLET_ID" --format PublicIPv4 --no-header)
say "Droplet addresses: private $DROPLET_PRIV_IP (used by Action Gateway), public $DROPLET_PUB_IP (SSH and UI)"

if dbfw | grep -q "droplet $DROPLET_ID\$"; then reused "database trusted source: Droplet $DROPLET"
else doctl databases firewalls append "$DB_ID" --rule "droplet:$DROPLET_ID" >/dev/null; created "database trusted source: Droplet $DROPLET only"; fi

OPERATOR_IP=$(curl -fsS https://api.ipify.org)
if doctl compute firewall list --format Name --no-header | grep -qx "$FIREWALL"; then reused "Droplet firewall $FIREWALL"
else
  doctl compute firewall create --name "$FIREWALL" --tag-names "$TAG" \
    --inbound-rules "protocol:tcp,ports:8080,address:${VPC_CIDR} protocol:tcp,ports:22,address:${OPERATOR_IP}/32" \
    --outbound-rules "protocol:tcp,ports:all,address:0.0.0.0/0 protocol:udp,ports:all,address:0.0.0.0/0" >/dev/null
  created "Droplet firewall $FIREWALL (8080 from $VPC_CIDR only)"
  echo "$FIREWALL" > state/fw_created   # teardown deletes the firewall only when this script created it
fi
# Allow this machine's current IP to SSH and to reach the demo UI. Re-runs add the new IP if it changed.
FW_ID=$(doctl compute firewall list --format ID,Name --no-header | awk -v n="$FIREWALL" '$2==n{print $1}')
FW_RULES=$(doctl compute firewall get "$FW_ID" --format InboundRules --no-header)
for port in 22 8000; do
  case "$FW_RULES" in
    *"ports:$port,address:$OPERATOR_IP/32"*) ;;
    *) doctl compute firewall add-rules "$FW_ID" --inbound-rules "protocol:tcp,ports:$port,address:$OPERATOR_IP/32" >/dev/null
       ok "opened port $port to your IP $OPERATOR_IP";;
  esac
done

printf '  ...   waiting for SSH on %s ' "$DROPLET_PUB_IP"
for i in $(seq 1 30); do
  if rssh -o BatchMode=yes -o ConnectTimeout=5 "root@$DROPLET_PUB_IP" true 2>/dev/null; then echo; break; fi
  [ "$i" = 30 ] && { echo; fail "SSH to $DROPLET_PUB_IP never came up (the Droplet may still be booting: re-run deploy.sh; if SSH_KEY_ID is set, is that key loaded in ssh-agent?)"; }
  printf '.'; sleep 10
done
ok "SSH is up"

# ---------------------------------------------------------------------------------------------------------
step "Install the MCP server and the demo UI on the Droplet" \
  "Each runs as its own unprivileged user under systemd with its own 0600 env file: the MCP server holds the" \
  "mcp_svc password, the UI holds a DO token, and neither can read the other's secret."
UI_PASSWORD="${UI_PASSWORD:-$(openssl rand -base64 18 | tr -d '/+=')}"
if ! grep -q '^UI_PASSWORD=' .env; then printf 'UI_PASSWORD=%s\n' "$UI_PASSWORD" >> .env; ok "generated a UI password and saved it to .env as UI_PASSWORD"; fi
UI_DO_TOKEN="${UI_DO_TOKEN:-$DIGITALOCEAN_TOKEN}"   # set UI_DO_TOKEN in .env to a narrower token if you have one
SSHD="root@$DROPLET_PUB_IP"
say "installing Python and creating service users (about 1 minute on a new Droplet)"
# A new Droplet is still running first-boot apt work, which holds the apt lock. Wait for it, wait on the lock,
# and keep the output so a failure says why (this step used to fail silently and leave a venv without pip).
rssh "$SSHD" 'set -e; export DEBIAN_FRONTEND=noninteractive; mkdir -p /opt/ag-mcp /opt/ag-ui/static /etc/ag-mcp /etc/ag-ui
  cloud-init status --wait >/dev/null 2>&1 || true
  apt-get -o DPkg::Lock::Timeout=300 update -qq && apt-get -o DPkg::Lock::Timeout=300 install -y -qq python3-venv
  dpkg -s python3-venv >/dev/null 2>&1 || { echo "python3-venv did not install" >&2; exit 1; }
  id agmcp >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin agmcp
  id agui  >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin agui' >/dev/null 2>state/apt.err \
  || { tail -5 state/apt.err >&2; fail "could not install python3-venv on the Droplet (see above): re-run deploy.sh, or ssh $SSHD and run apt-get install python3-venv"; }
say "copying code and env files"
rscp -q mcp-server/server.py mcp-server/requirements.txt "$SSHD:/opt/ag-mcp/"
rscp -q ui/server.py ui/requirements.txt "$SSHD:/opt/ag-ui/"
rscp -q ui/static/index.html "$SSHD:/opt/ag-ui/static/"
( umask 077; printf 'DATABASE_URL=%s\nPORT=8080\n' "$MCP_SVC_DATABASE_URL" > state/ag-mcp.env
  printf 'DO_TOKEN=%s\nUI_PASSWORD=%s\nSESSION_NAME=%s\n' "$UI_DO_TOKEN" "$UI_PASSWORD" "$SESSION_NAME" > state/ag-ui.env )
rscp -q state/ag-mcp.env "$SSHD:/etc/ag-mcp/env"; rscp -q state/ag-ui.env "$SSHD:/etc/ag-ui/env"; rm -f state/ag-mcp.env state/ag-ui.env
unset MCP_SVC_DATABASE_URL UI_DO_TOKEN
rscp -q scripts/remote/ag-mcp.service scripts/remote/ag-ui.service "$SSHD:/etc/systemd/system/"
say "installing Python packages and starting the services"
rssh "$SSHD" 'chown agmcp:agmcp /etc/ag-mcp/env && chmod 600 /etc/ag-mcp/env && chown agui:agui /etc/ag-ui/env && chmod 600 /etc/ag-ui/env
python3 -m venv /opt/ag-mcp/venv && /opt/ag-mcp/venv/bin/pip install -q -r /opt/ag-mcp/requirements.txt
python3 -m venv /opt/ag-ui/venv && /opt/ag-ui/venv/bin/pip install -q -r /opt/ag-ui/requirements.txt
systemctl daemon-reload && systemctl enable ag-mcp ag-ui >/dev/null 2>&1 && systemctl restart ag-mcp ag-ui' >/dev/null
SVC=$(rssh "$SSHD" 'sleep 2; systemctl is-active ag-mcp ag-ui | tr "\n" " "')
case "$SVC" in "active active "*) ok "ag-mcp (MCP server, :8080) and ag-ui (demo UI, :8000) are running";;
  *) fail "services not running ($SVC): check with ssh $SSHD journalctl -u ag-mcp -u ag-ui";; esac

# ---------------------------------------------------------------------------------------------------------
step "Register the MCP server in Action Gateway" \
  "Adds '$PROVIDER' as a custom tool provider reached over a private connection into the VPC, then enables" \
  "exactly five tools. The agent will only ever see these tools, never the database or its password."
# Request shapes verified by a live probe against the API: a private http endpoint needs network.vpc,
# credential {"none":{}} is accepted, and the provider slug equals serverRef.
agcall() { # method path body: fails on anything but 2xx, except 409 (already exists)
  local code
  code=$(curl -sS -o state/ag.out -w '%{http_code}' -X "$1" "$API$2" \
    -H "Authorization: Bearer $DIGITALOCEAN_TOKEN" -H "Content-Type: application/json" -d "$3")
  case "$code" in 2*) return 0;; 409) return 2;; *) fail "Action Gateway $1 $2 returned HTTP $code: $(head -c 300 state/ag.out)";; esac
}
agget() { curl -fsS -H "Authorization: Bearer $DIGITALOCEAN_TOKEN" "$API$1" 2>/dev/null || true; }
# If the Droplet was recreated, the registration still points at the old private IP and a re-register returns 409.
REG_EP=$(agget /v2/action-gateway/mcp-servers/$PROVIDER | python3 -c 'import sys,json
try: d=json.load(sys.stdin); print((d.get("mcp_server") or d.get("mcpServer") or d).get("endpoint",""))
except Exception: pass')
CONNS=$(agget "/v2/action-gateway/connections?provider=$PROVIDER")
CONN_IDS=$(printf '%s' "$CONNS" | python3 -c 'import sys,json
try: [print(c["id"]) for c in json.load(sys.stdin).get("connections",[]) if c.get("provider")==sys.argv[1]]
except Exception: pass' "$PROVIDER")
STALE_CONN=$(printf '%s' "$CONNS" | python3 -c 'import sys,json
ip=sys.argv[1]
try:
    for c in json.load(sys.stdin).get("connections",[]):
        hosts=[d.get("host") for d in ((c.get("network") or {}).get("vpc") or {}).get("destinations",[])]
        if c.get("provider")==sys.argv[2] and ip not in hosts: print(c["id"])
except Exception: pass' "$DROPLET_PRIV_IP" "$PROVIDER")
if { [ -n "$REG_EP" ] && [ "$REG_EP" != "http://$DROPLET_PRIV_IP:8080/mcp" ]; } || [ -n "$STALE_CONN" ]; then
  warn "the existing registration points at an old Droplet IP; deleting it so it can be registered again"
  for c in $CONN_IDS; do curl -fsS -o /dev/null -X DELETE -H "Authorization: Bearer $DIGITALOCEAN_TOKEN" "$API/v2/action-gateway/connections/$c"; done
  curl -fsS -o /dev/null -X DELETE -H "Authorization: Bearer $DIGITALOCEAN_TOKEN" "$API/v2/action-gateway/mcp-servers/$PROVIDER" || true
  sleep 5
fi
rc=0; agcall POST /v2/action-gateway/mcp-servers \
  "{\"serverRef\":\"$PROVIDER\",\"endpoint\":\"http://$DROPLET_PRIV_IP:8080/mcp\",\"credentialRefSource\":\"none\",\"description\":\"Ticket review tools (demo)\",\"network\":{\"vpc\":{\"vpc_uuid\":\"$VPC_ID\"}}}" || rc=$?
[ "$rc" = 2 ] && reused "tool provider $PROVIDER" || created "tool provider $PROVIDER -> http://$DROPLET_PRIV_IP:8080/mcp (private)"
rc=0; agcall POST /v2/action-gateway/connections \
  "{\"provider\":\"$PROVIDER\",\"user_id\":\"$ACTOR_ID\",\"credential\":{\"none\":{}},\"network\":{\"vpc\":{\"vpc_uuid\":\"$VPC_ID\",\"destinations\":[{\"host\":\"$DROPLET_PRIV_IP\",\"port\":8080}]}}}" || rc=$?
[ "$rc" = 2 ] && reused "private connection for actor $ACTOR_ID" || created "private connection for actor $ACTOR_ID (may reach only $DROPLET_PRIV_IP:8080)"
agcall POST /v2/action-gateway/mcp-servers/$PROVIDER/resync "{\"user_id\":\"$ACTOR_ID\"}" || true
ok "Action Gateway discovered the server's tools"
agcall PUT /v2/action-gateway/mcp-servers/$PROVIDER/tools "{\"enabledToolSlugs\":[\"${PROVIDER}_get_ticket\",\"${PROVIDER}_list_tickets\",\"${PROVIDER}_find_duplicates\",\"${PROVIDER}_update_ticket\",\"${PROVIDER}_mark_duplicate\"]}" || true
ok "enabled 5 tools: reads get_ticket, list_tickets, find_duplicates; writes update_ticket, mark_duplicate"
rm -f state/ag.out

# ---------------------------------------------------------------------------------------------------------
step "Group resources and check the agent spec" \
  "Moves the Droplet and database into the project, and renders and validates the agent spec (the agent's model," \
  "tools, approval rules and skills) before you create a session from it."
doctl projects resources assign "$PROJECT_ID" --resource "do:droplet:$DROPLET_ID" --resource "do:dbaas:$DB_ID" >/dev/null
ok "Droplet and database are in project $PROJECT_NAME"
render_spec
if doctl harness-runtime validate "$SPEC_FILE" >/dev/null 2>&1; then ok "agent spec is valid ($SPEC_FILE, from spec/ticket-agent.yaml with your demo name filled in)"
else warn "spec validation reported a problem: run doctl harness-runtime validate $SPEC_FILE"; fi

# ---------------------------------------------------------------------------------------------------------
printf '\n%sDone in %s.%s ' "$_B$_G" "$(elapsed)" "$_N"
printf 'Created %d, reused %d.\n' "${#CREATED[@]}" "${#REUSED[@]}"
cat <<EOF

What you have now
  Database     $DB_NAME, $TICKETS tickets, reachable only from the Droplet
  MCP server   http://$DROPLET_PRIV_IP:8080/mcp  (VPC only, registered in Action Gateway as $PROVIDER)
  Demo UI      http://$DROPLET_PUB_IP:8000  (user: demo, password: UI_PASSWORD in .env; open to $OPERATOR_IP only)

Next steps
  1. Test the data path without a model (about 1 minute, resets the tickets after):
       ./scripts/e2e_gateway_test.sh
EOF
if session_exists; then
  echo "  2. The agent session $SESSION_NAME already exists. If you changed the spec, recreate it:"
  echo "       doctl harness-runtime remove $SESSION_NAME && doctl harness-runtime create --spec $SPEC_FILE --interactive=false"
else
  echo "  2. Create the agent session (about 10 seconds):"
  echo "       doctl harness-runtime create --spec $SPEC_FILE --interactive=false"
fi
cat <<EOF
  3. Open the demo UI: http://$DROPLET_PUB_IP:8000
  Also: ./scripts/allow_ip.sh <ip> (open the UI to another IP), ./scripts/reset_demo.sh (between runs),
        ./scripts/teardown.sh (remove everything)
EOF
