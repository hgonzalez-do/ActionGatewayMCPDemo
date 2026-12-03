# Shared setup for the scripts in this folder. Source it; do not run it.
#   - loads .env (exported, so child processes such as doctl see the values)
#   - makes doctl use the .env token rather than whatever doctl context is active
#   - resolves ACTOR_ID (Action Gateway actor) and fails fast if it cannot
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[ -f .env ] && { set -a; source .env; set +a; }   # .env is optional: every setting can also come from the environment
: "${DIGITALOCEAN_TOKEN:?set DIGITALOCEAN_TOKEN (in .env or the environment): a DigitalOcean API token}"
DB_SIZE="${DB_SIZE:-db-intel-1vcpu-1gb}"
export DIGITALOCEAN_ACCESS_TOKEN="$DIGITALOCEAN_TOKEN"
export PATH="/opt/homebrew/opt/libpq/bin:/usr/local/opt/libpq/bin:$PATH"   # psql from Homebrew's keg-only libpq

REGION=ric1
API=https://api.digitalocean.com
mkdir -p state

# ---- One demo name, like perky-pigeon, for EVERY asset this demo creates. ----
# Fixed names (ag-demo, ticket-db, ...) can collide with things already in a customer's account, so the name is
# generated once, checked against what exists, and saved in state/demo_name. Teardown only touches assets that
# carry it. To choose your own, set DEMO_NAME in .env (lowercase letters, digits and hyphens).
_ADJ=(perky plucky zesty jolly breezy dapper snappy peppy sunny spry quirky nifty cheery chipper bouncy zippy mellow witty bright lively)
_ANI=(pigeon otter badger heron falcon walrus lemur gecko marmot puffin ferret toucan bison koala moose osprey quokka raccoon sparrow tapir)
new_demo_name() { # prints an adjective-animal name that no existing resource in the account starts with
  local taken n i
  taken=$( { doctl compute droplet list --format Name --no-header; doctl databases list --format Name --no-header
             doctl vpcs list --format Name --no-header; doctl projects list --format Name --no-header
             doctl compute ssh-key list --format Name --no-header; doctl compute firewall list --format Name --no-header; } 2>/dev/null )
  for i in $(seq 1 50); do
    n="${_ADJ[RANDOM % ${#_ADJ[@]}]}-${_ANI[RANDOM % ${#_ANI[@]}]}"
    printf '%s\n' "$taken" | grep -qE "^$n(\$|-)" || { echo "$n"; return; }
  done
  echo "$n-$(openssl rand -hex 2)"
}
DEMO_NAME="${DEMO_NAME:-$(cat state/demo_name 2>/dev/null || true)}"
if [ -z "$DEMO_NAME" ] && [ "${LIB_CREATE_NAME:-0}" = 1 ]; then
  DEMO_NAME=$(new_demo_name); echo "$DEMO_NAME" > state/demo_name
fi
[ -n "$DEMO_NAME" ] || { echo "no demo name yet: run ./scripts/deploy.sh first (it picks one and saves it in state/demo_name)"; exit 1; }
[[ "$DEMO_NAME" =~ ^[a-z][a-z0-9-]{2,24}$ ]] || { echo "DEMO_NAME '$DEMO_NAME' must be 3-25 chars: lowercase letters, digits, hyphens, starting with a letter"; exit 1; }
export DEMO_NAME
TAG=$DEMO_NAME                 # Droplet and database tag
PROJECT_NAME=$DEMO_NAME        # DigitalOcean project
VPC_NAME=$DEMO_NAME            # private network
DB_NAME=$DEMO_NAME-pg          # Managed PostgreSQL cluster
DROPLET=$DEMO_NAME-mcp         # MCP server + UI Droplet
FIREWALL=$DEMO_NAME-fw         # Droplet firewall
SESSION_NAME=$DEMO_NAME        # Harness Runtime session (its Agent Configs are named $DEMO_NAME-<hash>)
PROVIDER=$DEMO_NAME            # Action Gateway tool provider; its tools are ${PROVIDER}_get_ticket, ...
SSH_KEY_NAME=$DEMO_NAME        # DigitalOcean SSH key generated for this demo
SSH_KEY_FILE=state/$DEMO_NAME.key
SPEC_FILE=state/$DEMO_NAME-agent.yaml   # spec/ticket-agent.yaml with the names above filled in

# ssh/scp as the generated key, with a known_hosts file of its own (a reused IP never trips a host-key warning,
# and the user's ~/.ssh/known_hosts is left alone). If SSH_KEY_ID in .env names a key you hold, ssh uses your agent.
rssh() { local k=(); [ -f "$SSH_KEY_FILE" ] && k=(-i "$SSH_KEY_FILE" -o IdentitiesOnly=yes)
  ssh "${k[@]}" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=state/known_hosts "$@"; }
rscp() { local k=(); [ -f "$SSH_KEY_FILE" ] && k=(-i "$SSH_KEY_FILE" -o IdentitiesOnly=yes)
  scp "${k[@]}" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=state/known_hosts "$@"; }
# Fill the demo name into the agent spec (provider and tool names, session name).
render_spec() { sed -e "s/ticket-db/$PROVIDER/g" -e "1s/^name: .*/name: $SESSION_NAME/" spec/ticket-agent.yaml > "$SPEC_FILE"; }

# The Action Gateway connection must belong to the same actor as the Harness Runtime session that uses it.
# For a user-created session that is the part of the account email before the @ (verified live for one account).
# If your Action Gateway Sessions page shows a different actor ID, set ACTOR_ID in .env.
if [ -z "${ACTOR_ID:-}" ]; then
  ACTOR_ID=$(doctl account get --format Email --no-header 2>/dev/null | cut -d@ -f1)
fi
: "${ACTOR_ID:?could not derive ACTOR_ID from doctl account get; set ACTOR_ID in .env}"
export ACTOR_ID

droplet_ip() { # public|private
  doctl compute droplet list --format Name,PublicIPv4,PrivateIPv4 --no-header \
    | awk -v n="$DROPLET" -v w="$1" '$1==n{print (w=="private") ? $3 : $2}'
}

session_exists() { # exit 0 if a live session named $SESSION_NAME exists
  doctl harness-runtime list -o json 2>/dev/null | python3 -c 'import sys,json
n=sys.argv[1]
try:
    d=json.load(sys.stdin); d=d.get("sessions",d) if isinstance(d,dict) else d
    sys.exit(0 if any(s.get("name")==n for s in d) else 1)
except Exception: sys.exit(1)' "$SESSION_NAME"
}

# ---- Output helpers: every script uses these so the terminal explains what is happening. ----
# Color only on an interactive terminal, and never when NO_COLOR is set (https://no-color.org).
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  _B=$'\e[1m'; _D=$'\e[2m'; _G=$'\e[32m'; _Y=$'\e[33m'; _R=$'\e[31m'; _C=$'\e[36m'; _N=$'\e[0m'
else
  _B=''; _D=''; _G=''; _Y=''; _R=''; _C=''; _N=''
fi
_T0=$SECONDS; _STEP=0; STEPS_TOTAL=${STEPS_TOTAL:-0}; CREATED=(); REUSED=()
elapsed() { local s=$((SECONDS - _T0)); printf '%dm%02ds' $((s / 60)) $((s % 60)); }
# banner "Title" "line" "line"...    script intro: what it does, how long, what it costs
banner() { printf '\n%s%s%s\n' "$_B" "$1" "$_N"; shift; local l; for l in "$@"; do printf '  %s\n' "$l"; done; }
# step "Title" "why" "why"...          numbered section header with a short explanation
step() {
  _STEP=$((_STEP + 1)); printf '\n%s[%d/%d] %s%s\n' "$_B$_C" "$_STEP" "$STEPS_TOTAL" "$1" "$_N"; shift
  local l; for l in "$@"; do printf '      %s%s%s\n' "$_D" "$l" "$_N"; done
}
say()     { printf '  ...   %s\n' "$*"; }                                       # progress / about to do
ok()      { printf '  %sok%s    %s %s(%s)%s\n' "$_G" "$_N" "$*" "$_D" "$(elapsed)" "$_N"; }
warn()    { printf '  %swarn%s  %s\n' "$_Y" "$_N" "$*"; }
fail()    { printf '  %sFAIL%s  %s\n' "$_R" "$_N" "$*" >&2; exit 1; }
created() { CREATED+=("$1"); ok "created $1"; }
reused()  { REUSED+=("$1"); printf '  %sreuse%s %s (already exists)\n' "$_D" "$_N" "$1"; }
