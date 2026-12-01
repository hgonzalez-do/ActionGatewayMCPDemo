# Shared setup for the scripts in this folder. Source it; do not run it.
#   - loads .env (exported, so child processes such as doctl see the values)
#   - makes doctl use the .env token rather than whatever doctl context is active
#   - resolves ACTOR_ID (Action Gateway actor) and fails fast if it cannot
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[ -f .env ] || { echo "missing .env: copy .env.example to .env and fill it in"; exit 1; }
set -a; source .env; set +a
: "${DIGITALOCEAN_TOKEN:?set DIGITALOCEAN_TOKEN in .env}"
export DIGITALOCEAN_ACCESS_TOKEN="$DIGITALOCEAN_TOKEN"
export PATH="/opt/homebrew/opt/libpq/bin:/usr/local/opt/libpq/bin:$PATH"   # psql from Homebrew's keg-only libpq

REGION=ric1
TAG=ag-demo
DB_NAME=ag-demo-pg
DROPLET=ag-db-mcp
FIREWALL=ag-demo-fw
SESSION_NAME=ticket-reviewer
API=https://api.digitalocean.com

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
