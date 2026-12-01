"""Run on the Droplet as the agmcp user: put every ticket back to its seeded state.

mcp_svc may update exactly these four columns, so no admin credential is needed.
"""
import os
import psycopg

with psycopg.connect(os.environ["DATABASE_URL"], connect_timeout=8) as c:
    n = c.execute(
        "UPDATE support_tickets SET status = 'open', escalated = false, reviewer_note = NULL, duplicate_of = NULL"
        " WHERE status <> 'open' OR escalated OR reviewer_note IS NOT NULL OR duplicate_of IS NOT NULL"
    ).rowcount
print(f"reset {n} ticket(s)")
