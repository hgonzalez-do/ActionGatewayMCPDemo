#!/usr/bin/env bash
# Exercises the data path through Action Gateway with no model and no sandbox:
#   gateway endpoint (selection + policy) -> private connection -> MCP server on the Droplet -> Postgres.
# Creates one temporary endpoint ($DEMO_NAME-test) and deletes it on exit. Never prints the token.
# The test changes ticket data (an approved update, a refused duplicate link); it resets the tickets on exit.
set -uo pipefail
source "$(dirname "$0")/lib.sh"
banner "Action Gateway data-path test (no model, no agent)" \
  "Calls the tools directly through a temporary gateway endpoint with the same policy as the agent's spec:" \
  "gateway (tool selection + policy) -> private connection -> MCP server on the Droplet -> PostgreSQL." \
  "8 checks, about 1 minute. It changes some tickets while testing and resets them at the end."
explain() { printf '      %s%s%s\n' "$_D" "$*" "$_N"; }
API=https://api.digitalocean.com/v2/action-gateway
DP=https://actions.do-ai.run
H=(-H "Authorization: Bearer $DIGITALOCEAN_TOKEN" -H "Content-Type: application/json")
TICKET="${TICKET:-7}"
VPC_ID="${VPC_ID:-$(doctl vpcs list --format ID,Name --no-header | awk -v n="$VPC_NAME" '$2==n{print $1}')}"
: "${VPC_ID:?no VPC named $VPC_NAME found: run ./scripts/deploy.sh first (or set VPC_ID in .env if you reused another VPC)}"
pass=0; fail=0
check() { if [ "$2" = "ok" ]; then echo "PASS  $1"; pass=$((pass+1)); else echo "FAIL  $1  ($2)"; fail=$((fail+1)); fi; }

BODY=$(cat <<EOF
{"name":"$DEMO_NAME-test","version":{"actor_id":"$ACTOR_ID","network":{"vpcUuid":"$VPC_ID"},
 "tools":["${PROVIDER}_get_ticket","${PROVIDER}_list_tickets","${PROVIDER}_find_duplicates","${PROVIDER}_update_ticket","${PROVIDER}_mark_duplicate"],
 "policy":{"defaultAction":"deny","rules":[
   {"tool":"action_search","action":"allow"},
   {"tool":"action_invoke","action":"allow"},
   {"tool":"${PROVIDER}_get_ticket","action":"allow"},
   {"tool":"${PROVIDER}_list_tickets","action":"allow"},
   {"tool":"${PROVIDER}_find_duplicates","action":"allow"},
   {"tool":"${PROVIDER}_update_ticket","action":"ask"},
   {"tool":"${PROVIDER}_mark_duplicate","action":"ask"}]}}}
EOF
)
RESP=$(curl -sS "${H[@]}" -d "$BODY" "$API/endpoints")
EP=$(echo "$RESP" | python3 -c 'import sys,json
try: print(json.load(sys.stdin)["endpoint"]["id"])
except Exception: pass')
# VPC-bound versions may use a regional host: take the data-plane origin from the returned mcp_url.
DPH=$(echo "$RESP" | python3 -c 'import sys,json,urllib.parse
try: u=urllib.parse.urlparse(json.load(sys.stdin)["mcp_url"]); print(u.scheme+"://"+u.netloc)
except Exception: pass')
[ -n "$DPH" ] && DP="$DPH"
echo; say "temporary endpoint created; data plane $DP"
[ -n "$EP" ] || { echo "endpoint create failed: $(echo "$RESP" | head -c 400)"; exit 1; }
trap 'curl -sS -o /dev/null -X DELETE "${H[@]}" "$API/endpoints/$EP"; ./scripts/reset_demo.sh >/dev/null && say "tickets reset to their seeded state"' EXIT
sleep 5   # head-version propagation

invoke() { # slug json-args -> raw response
  curl -sS "${H[@]}" -H "X-Endpoint-Id: $EP" -X POST "$DP/tools/invoke" \
    -d "{\"tools\":[{\"tool\":\"$1\",\"arguments\":$2}]}"
}
field() { python3 -c 'import sys,json
d=json.load(sys.stdin); r=d["results"][0] if "results" in d else d
print(json.dumps(r)[:'"${2:-300}"'])' ; }

echo; echo "== 1. allowed read"; explain "get_ticket has an allow rule, so the row comes straight back."
R1=$(invoke ${PROVIDER}_get_ticket "{\"id\":$TICKET}"); echo "$R1" | field x 260
echo "$R1" | grep -q "customer_email" && check "get_ticket returns the row" ok || check "get_ticket returns the row" "no row in response"

echo; echo "== 2. update needs approval (policy: ask)"; explain "update_ticket has an ask rule: the gateway holds the call until a human approves."
UPD="{\"id\":$TICKET,\"status\":\"escalated\",\"escalated\":true,\"reviewer_note\":\"e2e test\"}"
R2=$(invoke ${PROVIDER}_update_ticket "$UPD"); echo "$R2" | field x 260
echo "$R2" | grep -q "requires_approval" && check "update blocked pending approval" ok || check "update blocked pending approval" "no requires_approval"
AID=$(echo "$R2" | python3 -c 'import sys,json,re
t=sys.stdin.read(); m=re.search(r"approval_id\"?[:=] ?\"?([0-9a-f-]{8,})",t); print(m.group(1) if m else "")')

echo; echo "== 3. tool outside the selection is denied"; explain "delete_ticket does not exist on the server or in the selection, so nothing can call it."
R3=$(invoke ${PROVIDER}_delete_ticket "{\"id\":$TICKET}"); echo "$R3" | field x 260
echo "$R3" | grep -q "action_invoke" && R3=""   # a meta-tool denial would be a false pass
echo "$R3" | grep -q -i -E "denied|not found|unknown|not in|selection|not available" && check "delete_ticket not callable" ok || check "delete_ticket not callable" "unexpected success"

echo; echo "== 4. approve out of band, repeat the same call"; explain "Approving needs the owner's DO token (an agent never has it). After approval the same call goes through."
if [ -n "$AID" ]; then
  curl -sS -o /dev/null -w "approve HTTP %{http_code}\n" -X POST "${H[@]}" -H "X-Endpoint-Id: $EP" "$DP/approvals/$AID" -d '{"decision":"approve"}'
  R4=$(invoke ${PROVIDER}_update_ticket "$UPD"); echo "$R4" | field x 260
  echo "$R4" | grep -q '"status": *"succeeded"' && check "approved update succeeds" ok || check "approved update succeeds" "no success in response"
else
  check "approved update succeeds" "no approval_id parsed from step 2"
fi
# Parse the tool output text of the first result: prints compact JSON of the tool result or the error message.
payload() { python3 -c 'import sys,json
d=json.load(sys.stdin); r=d["results"][0]["result"] if "results" in d else d["result"]
o=r.get("output",{})
print((o["text"] if "text" in o else json.dumps(o.get("result"))) if r.get("status")=="succeeded" else "ERR "+json.dumps(r.get("error",{}))[:400])'; }

echo; echo "== 5. find_duplicates: ticket 13 points at ticket 1 (same customer, older)"; explain "A read that ranks candidate duplicates; the agent makes the final call."
R5=$(invoke ${PROVIDER}_find_duplicates '{"id":13}' | payload); echo "$R5" | head -c 300; echo
echo "$R5" | python3 -c 'import sys,json
t=sys.stdin.read()
try:
    c=json.loads(t)["candidates"]; ok=c[0]["id"]==1 and c[0]["same_customer"] and c[0]["older"]
except Exception: ok=False
sys.exit(0 if ok else 1)' && check "find_duplicates ranks the original first" ok || check "find_duplicates ranks the original first" "unexpected candidates"

echo; echo "== 6. list_tickets returns rows without bodies"; explain "A read that lists the queue but leaves out ticket bodies to keep the agent's context small."
R6=$(invoke ${PROVIDER}_list_tickets '{"status":"any","limit":50}' | payload)
echo "$R6" | python3 -c 'import sys,json
rows=json.loads(sys.stdin.read()); sys.exit(0 if len(rows)>=19 and "body" not in rows[0] else 1)' && check "list_tickets lists the queue" ok || check "list_tickets lists the queue" "unexpected rows"

echo; echo "== 7. mark_duplicate needs approval, then the server refuses a cross-customer link"; explain "Even an approved wrong request fails: the MCP server only links tickets from the same customer."
BAD='{"id":18,"duplicate_of":5,"reason":"e2e guard test"}'
R7=$(invoke ${PROVIDER}_mark_duplicate "$BAD")
echo "$R7" | grep -q "requires_approval" && check "mark_duplicate waits for approval" ok || check "mark_duplicate waits for approval" "no requires_approval"
AID2=$(echo "$R7" | python3 -c 'import sys,re
t=sys.stdin.read(); m=re.search(r"approval_id\"?[:=] ?\"?([0-9a-f-]{8,})",t); print(m.group(1) if m else "")')
if [ -n "$AID2" ]; then
  curl -sS -o /dev/null -X POST "${H[@]}" -H "X-Endpoint-Id: $EP" "$DP/approvals/$AID2" -d '{"decision":"approve"}'
  R8=$(invoke ${PROVIDER}_mark_duplicate "$BAD" | payload); echo "$R8" | head -c 300; echo
  echo "$R8" | grep -q "not marked" && check "different customer is refused by the server" ok || check "different customer is refused by the server" "link was not refused"
else
  check "different customer is refused by the server" "no approval_id parsed"
fi
echo
if [ "$fail" = 0 ]; then printf '%spassed=%d failed=%d%s  The data path, policy and approvals work. Next: create the agent session.\n' "$_B$_G" "$pass" "$fail" "$_N"
else printf '%spassed=%d failed=%d%s  See the FAIL lines above and the Troubleshooting table in README.md.\n' "$_B$_R" "$pass" "$fail" "$_N"; fi
echo "(temporary endpoint deleted and tickets reset on exit)"
[ "$fail" = 0 ]
