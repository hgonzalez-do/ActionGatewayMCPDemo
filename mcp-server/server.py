"""Five-tool MCP server over Streamable HTTP. The tool schemas are the allowlist.

Reads: get_ticket, list_tickets, find_duplicates. Writes: update_ticket, mark_duplicate.

Reads DATABASE_URL from the environment (set from /etc/ag-mcp/env on the Droplet).
Never logs or returns the connection string.
"""
import difflib
import os
import re
from typing import Literal

import psycopg
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("ticket-db", host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))


def _conn():
    return psycopg.connect(os.environ["DATABASE_URL"], connect_timeout=5)


@mcp.tool()
def get_ticket(id: int) -> dict:
    """Return one support ticket by integer id."""
    with _conn() as c, c.cursor() as cur:
        cur.execute(
            "SELECT id, customer_email, subject, body, priority, status, escalated,"
            " reviewer_note, hours_waiting, duplicate_of, updated_at FROM support_tickets WHERE id = %s",
            (id,),
        )
        row = cur.fetchone()
        if row is None:
            raise ValueError(f"ticket {id} not found")
        cols = [d.name for d in cur.description]
        out = dict(zip(cols, row))
        out["updated_at"] = out["updated_at"].isoformat()
        return out


@mcp.tool()
def update_ticket(
    id: int,
    status: Literal["open", "escalated", "resolved"],
    escalated: bool,
    reviewer_note: str,
) -> dict:
    """Update status, escalated flag and reviewer note on one ticket. No other fields."""
    if len(reviewer_note) > 500:
        raise ValueError("reviewer_note must be 500 characters or fewer")
    with _conn() as c, c.cursor() as cur:
        cur.execute(
            "UPDATE support_tickets SET status=%s, escalated=%s, reviewer_note=%s"
            " WHERE id=%s AND status <> 'resolved' RETURNING id, status, escalated",
            (status, escalated, reviewer_note, id),
        )
        row = cur.fetchone()
        if row is None:
            raise ValueError(f"ticket {id} not found or already resolved")
        return {"id": row[0], "status": row[1], "escalated": row[2]}


def _words(t: dict) -> str:
    return re.sub(r"[^a-z0-9 ]+", " ", (t["subject"] + " " + t["body"]).lower())


@mcp.tool()
def list_tickets(status: Literal["open", "escalated", "resolved", "any"] = "open", limit: int = 25) -> list[dict]:
    """List tickets (id, customer, subject, status, duplicate_of) without bodies. Max 50, ordered by id."""
    limit = max(1, min(int(limit), 50))
    with _conn() as c, c.cursor() as cur:
        cur.execute(
            "SELECT id, customer_email, subject, status, duplicate_of FROM support_tickets"
            " WHERE (%s = 'any' OR status = %s) ORDER BY id LIMIT %s",
            (status, status, limit),
        )
        cols = [d.name for d in cur.description]
        return [dict(zip(cols, r)) for r in cur.fetchall()]


@mcp.tool()
def find_duplicates(id: int) -> dict:
    """Return candidate duplicates of one ticket: same customer first, then by text similarity (0 to 1).

    The agent decides whether a candidate really is a duplicate. `older` is true when the candidate has a lower id.
    """
    with _conn() as c, c.cursor() as cur:
        cur.execute("SELECT id, customer_email, subject, body, status, duplicate_of FROM support_tickets")
        cols = [d.name for d in cur.description]
        rows = [dict(zip(cols, r)) for r in cur.fetchall()]
    me = next((r for r in rows if r["id"] == id), None)
    if me is None:
        raise ValueError(f"ticket {id} not found")
    out = []
    for r in rows:
        if r["id"] == id or r["duplicate_of"] is not None:
            continue
        sim = difflib.SequenceMatcher(None, _words(me), _words(r)).ratio()
        out.append({"id": r["id"], "customer_email": r["customer_email"], "subject": r["subject"],
                    "body": r["body"][:200], "status": r["status"], "older": r["id"] < id,
                    "same_customer": r["customer_email"] == me["customer_email"], "similarity": round(sim, 2)})
    out.sort(key=lambda x: (not x["same_customer"], -x["similarity"]))
    return {"ticket": {"id": me["id"], "customer_email": me["customer_email"], "subject": me["subject"],
                       "body": me["body"][:200], "status": me["status"], "duplicate_of": me["duplicate_of"]},
            "candidates": out[:6]}


@mcp.tool()
def mark_duplicate(id: int, duplicate_of: int, reason: str) -> dict:
    """Mark ticket `id` as a duplicate of an older ticket from the same customer and resolve it.

    Refused unless: same customer, `duplicate_of` has a lower id and is not itself a duplicate,
    and ticket `id` is still unresolved.
    """
    reason = reason.strip()
    if not reason or len(reason) > 300:
        raise ValueError("reason must be 1 to 300 characters")
    with _conn() as c, c.cursor() as cur:
        cur.execute(
            "UPDATE support_tickets t SET status = 'resolved', escalated = false, duplicate_of = o.id,"
            " reviewer_note = %s FROM support_tickets o"
            " WHERE t.id = %s AND o.id = %s AND o.id < t.id AND o.customer_email = t.customer_email"
            " AND o.duplicate_of IS NULL AND t.duplicate_of IS NULL AND t.status <> 'resolved'"
            " RETURNING t.id, o.id",
            (f"Duplicate of #{duplicate_of}: {reason}", id, duplicate_of),
        )
        row = cur.fetchone()
        if row is None:
            raise ValueError("not marked: the ticket must be unresolved, from the same customer as an older "
                             "original, and the original must not itself be a duplicate")
        return {"id": row[0], "status": "resolved", "duplicate_of": row[1]}


if __name__ == "__main__":
    mcp.run(transport="streamable-http")
