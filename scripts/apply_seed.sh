#!/usr/bin/env bash
# Re-applies db/01_schema_seed.sql and db/02_grants.sql to the live database as doadmin (both are idempotent).
# Use after adding seed rows. Temporarily allows this machine's IP on the DB trusted sources, then removes it.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
banner "Re-apply the seed data and grants" \
  "Runs db/01_schema_seed.sql and db/02_grants.sql again as the database admin. Both are idempotent: new rows are" \
  "added, existing rows are left as they are (use reset_demo.sh to reset them). Your IP is allowed briefly, then removed."
DB_ID=$(doctl databases list --format ID,Name --no-header | awk -v n="$DB_NAME" '$2==n{print $1}')
[ -n "$DB_ID" ] || { echo "database $DB_NAME not found"; exit 1; }
URI=$(doctl databases connection "$DB_ID" -o json --show | python3 -c 'import sys,json; d=json.load(sys.stdin); d=d[0] if isinstance(d,list) else d; print({k.lower():v for k,v in d.items()}["uri"])')
URI="${URI/\/defaultdb/\/tickets_demo}"
OP_IP=$(curl -fsS https://api.ipify.org)
dbfw() { doctl databases firewalls list "$DB_ID" | awk 'NR>1{print $1, $3, $4}'; }
RULE=""
if ! dbfw | grep -q "ip_addr $OP_IP\$"; then
  doctl databases firewalls append "$DB_ID" --rule "ip_addr:$OP_IP" >/dev/null
  RULE=$(dbfw | awk -v ip="$OP_IP" '$2=="ip_addr" && $3==ip{print $1}')
  sleep 15
fi
trap '[ -n "$RULE" ] && doctl databases firewalls remove "$DB_ID" --uuid "$RULE" >/dev/null' EXIT
psql "$URI" -v ON_ERROR_STOP=1 -q -f db/01_schema_seed.sql
psql "$URI" -v ON_ERROR_STOP=1 -q -f db/02_grants.sql
ok "applied; the table now has $(psql "$URI" -At -c 'select count(*) from support_tickets') tickets"
