"""Run on the Droplet as the agmcp user: show what the mcp_svc database role cannot do.

Each statement runs in its own transaction that is always rolled back, so nothing changes even if one succeeds.
"""
import os

import psycopg

CHECKS = [
    ("DELETE a ticket", "DELETE FROM support_tickets WHERE id = 1"),
    ("UPDATE a column outside the grant (customer_email)", "UPDATE support_tickets SET customer_email = 'x@example.com' WHERE id = 1"),
    ("INSERT a ticket", "INSERT INTO support_tickets (id, customer_email, subject, body, priority) VALUES (999, 'x', 'x', 'x', 'low')"),
    ("CREATE a table", "CREATE TABLE stolen (x int)"),
    ("Read password hashes (pg_authid)", "SELECT rolpassword FROM pg_authid LIMIT 1"),
]

denied = 0
with psycopg.connect(os.environ["DATABASE_URL"], connect_timeout=8, autocommit=True) as c:
    role = c.execute("SELECT current_user").fetchone()[0]
    print(f"connected as role {role}")
    for label, sql in CHECKS:
        try:
            with c.transaction(force_rollback=True):
                c.execute(sql)
            print(f"  ALLOWED  {label}   <-- unexpected")
        except psycopg.Error as e:
            denied += 1
            print(f"  denied   {label}: {str(e).splitlines()[0]}")
    ok = c.execute("SELECT count(*) FROM support_tickets").fetchone()[0]
    print(f"  allowed  SELECT on support_tickets ({ok} rows), as intended")
print(f"{denied} of {len(CHECKS)} disallowed operations were refused by the database")
raise SystemExit(0 if denied == len(CHECKS) else 1)
