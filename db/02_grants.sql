-- Run as doadmin against tickets_demo, after `doctl databases user create <id> mcp_svc`.
-- mcp_svc can read the table and update exactly four columns. Nothing else.
REVOKE ALL ON DATABASE tickets_demo FROM mcp_svc;
GRANT CONNECT ON DATABASE tickets_demo TO mcp_svc;
GRANT USAGE ON SCHEMA public TO mcp_svc;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM mcp_svc;
GRANT SELECT ON support_tickets TO mcp_svc;
GRANT UPDATE (status, escalated, reviewer_note, duplicate_of) ON support_tickets TO mcp_svc;
-- updated_at is stamped by a trigger so the role does not need UPDATE on it.
ALTER ROLE mcp_svc NOCREATEDB;

CREATE OR REPLACE FUNCTION touch_updated_at() RETURNS trigger AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END; $$ LANGUAGE plpgsql;
DROP TRIGGER IF EXISTS trg_touch ON support_tickets;
CREATE TRIGGER trg_touch BEFORE UPDATE ON support_tickets
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();
