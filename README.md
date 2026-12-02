# Action Gateway MCP Demo

*A Harness Runtime agent works on a PostgreSQL database through a private MCP server and Action Gateway, without ever holding a database credential.*

An AI agent running in **DigitalOcean Harness Runtime** reviews a support ticket in a **Managed PostgreSQL** database and updates it, with no database credential ever in the agent's sandbox, prompt or model context. Every database operation goes through **Action Gateway**, which exposes only a small fixed set of tools (three reads and two writes), and every write waits for a human approval.

> **Status:** public-preview products (Harness Runtime and Action Gateway). Behaviour described here was verified end to end in `ric1` in November 2026; claims about product behaviour reflect that point in time and may change.

## Before you use this

- **This is a demo, not production.** It builds on public-preview products whose APIs, limits and behaviour can change without notice.
- **It creates billable resources** (about $33 a month while running: a Managed PostgreSQL node, a Droplet, plus per-run inference and Harness Runtime usage). `scripts/teardown.sh` removes what `deploy.sh` created. Run it when you are done.
- **The demo UI is plain HTTP with Basic auth** and holds a DigitalOcean API token. Keep its firewall rule limited to your own IP, and give it a narrow token through `UI_DO_TOKEN` instead of a full-access one.
- **You never supply a model key, but the sandbox still has one.** When the session is created, the platform mints a DigitalOcean Inference key and places it in the sandbox as `HARNESS_INFERENCE_API_KEY`, because the agent calls the model from there. That key grants model access only. No database credential ever enters the sandbox, and that separation is the point of the demo.
- Never commit `.env`. It is git-ignored.

## Prerequisites

- A DigitalOcean team with **Action Gateway and Harness Runtime** access, and **VPC access plus private discovery enabled** for Action Gateway (needs DO Support). Region: **`ric1`** only.
- `doctl` with a token that can write Action Gateway resources, create VPCs, databases, Droplets and firewalls. A "full access" token is easiest; use a narrower one for the UI (`UI_DO_TOKEN`).
- Serverless Inference needs no key from you: the spec sets only `HARNESS_INFERENCE_MODEL: kimi-k3`, and `doctl harness-runtime create` mints a DigitalOcean Inference key for the session. That key is still readable inside the sandbox, but it is a model key, not a DB credential.
- Nothing else in your account is needed. `deploy.sh` generates an SSH key pair for the demo and uploads the public key, so it works the same in an empty account and in one full of resources.
- A macOS or Linux shell (on Windows, use WSL) with `doctl` (tested with 2.11; needs the `harness-runtime` command), `psql` (macOS: `brew install libpq`; Debian/Ubuntu: `apt install postgresql-client`), `python3`, `ssh`, `scp`, `curl` and `openssl`.
- Funds in a Harness Runtime balance.

`./scripts/preflight.sh` checks everything above that can be checked without creating anything. VPC access, create permissions and the balance cannot be checked read-only, so confirm those yourself.

## Names: nothing can collide with your account

Every asset is named from one generated name such as `perky-pigeon`, chosen on the first run so that nothing already in your account starts with it, and saved in `state/demo_name`. That covers the project, VPC, database (`<name>-pg`), Droplet (`<name>-mcp`), firewall (`<name>-fw`), SSH key, Action Gateway tool provider (so the tools are `<name>_get_ticket` and so on) and the agent session. The agent spec is filled in from `spec/ticket-agent.yaml` into `state/<name>-agent.yaml`. `teardown.sh` removes only assets carrying the name, and the first run needs no existing VPC, key or project. To pick your own name, set `DEMO_NAME` in `.env`.

## What it shows

> The agent does useful work on your data, but it can't leak or misuse credentials it never has, and you control exactly which operations it can perform.

| Claim | How it is enforced |
|---|---|
| The agent holds no DB host, user or password | The sandbox only gets an Action Gateway MCP URL. The database password lives on the MCP host only. |
| Only five operations exist | The MCP server exposes three reads (`get_ticket`, `list_tickets`, `find_duplicates`) and two writes (`update_ticket`, `mark_duplicate`). No SQL string, no DELETE, no other table. |
| Gateway limits what is callable | The endpoint selects only those five tools. Anything else returns "tool not found". |
| A human approves writes | Both writes (`update_ticket`, `mark_duplicate`) have an `ask` policy. The run pauses until someone approves or rejects. |
| The database enforces it again | Role `mcp_svc` has `SELECT` on one table and `UPDATE` on four columns (`status`, `escalated`, `reviewer_note`, `duplicate_of`). `scripts/prove_least_privilege.sh` shows DELETE, INSERT, other columns and DDL being refused. |
| The agent cannot reach the MCP host or DB directly | Egress allowlist, sandbox not on the VPC, DB trusted source is the Droplet only, Droplet firewall allows the VPC only. |

## Architecture

```mermaid
flowchart LR
  OP["Operator<br/>deploy.sh, doctl, UI in browser"]
  subgraph HR["Harness Runtime (ric1)"]
    AG1["Sandbox: Claude Code<br/>no DB secret<br/>egress allowlist"]
  end
  subgraph GW["Action Gateway (ric1)"]
    EP["Endpoint<br/>5 tools: 3 reads, 2 writes<br/>policy: allow / ask"]
    CN["Private connection: ticket-db"]
  end
  subgraph VPC["Your VPC (ric1)"]
    MCP["Droplet<br/>MCP server :8080<br/>demo UI :8000"]
    DB[("Managed PostgreSQL<br/>role mcp_svc<br/>column-level grants")]
  end
  MODEL["DO Serverless Inference"]
  AG1 -->|"MCP tool call"| EP
  EP --> CN -->|"private HTTP"| MCP -->|"TLS"| DB
  AG1 -->|"inference"| MODEL
  EP -.->|"ask: approval"| OP
  OP -->|"prompts, approvals"| HR
  OP -.->|"provisions"| MCP
```

## Request flow

One agent run, from prompt to updated row. Blue is the read, amber is the write that needs a human.

```mermaid
sequenceDiagram
  autonumber
  actor You as You (browser)
  participant UI as Demo UI (Droplet)
  participant HR as Harness Runtime (agent sandbox)
  participant INF as Serverless Inference (model)
  participant AG as Action Gateway
  participant MCP as MCP server (Droplet)
  participant DB as Managed PostgreSQL

  You->>UI: Prompt - review ticket 6
  UI->>HR: Send input (wakes the session if asleep)
  HR-->>UI: Live event stream (SSE)
  UI-->>You: Stages and console update

  HR->>INF: Reason about the task
  INF-->>HR: Call get_ticket

  rect rgba(0, 105, 255, 0.10)
    Note over HR,DB: Read - policy allow, no DB credential in the sandbox
    HR->>AG: MCP tool call get_ticket
    AG->>AG: Check tool selection and policy
    AG->>MCP: Private connection inside the VPC
    MCP->>DB: SELECT as role mcp_svc
    DB-->>MCP: Ticket row
    MCP-->>AG: Result
    AG-->>HR: Result
  end

  HR->>INF: Apply the rubric
  INF-->>HR: Call update_ticket

  rect rgba(217, 119, 6, 0.14)
    Note over HR,DB: Write - policy ask, a human decides
    HR->>AG: MCP tool call update_ticket
    AG-->>HR: Approval required
    HR-->>UI: Approval request event
    UI-->>You: Approve or Reject
    You->>UI: Decision
    UI->>HR: Resolve approval
    alt Approved
      HR->>AG: Retry the same call
      AG->>MCP: Private connection
      MCP->>DB: UPDATE granted columns only
      DB-->>MCP: OK
      MCP-->>AG: Result
      AG-->>HR: Result
    else Rejected
      HR-->>HR: Call denied, agent stops
    end
  end

  HR->>INF: Summarise the outcome
  HR-->>UI: Run complete with cost
  UI-->>You: All stages done
```

What to notice in this flow:

- **Steps 7 to 13.** The agent asks for ticket data but never connects to the database. The database password exists only on the MCP host, behind Action Gateway and the private VPC connection.
- **Steps 16 to 21.** The write pauses at Action Gateway until a person decides. The agent cannot approve its own request, because approving needs the operator's DO token, which is not in the sandbox.
- **Steps 3 and 4.** This event stream stays open for the whole run. It drives the stage tracker and console in the UI, and the session log keeps the audit trail.

Where each secret lives:

| Secret | Location | Who can read it |
|---|---|---|
| `mcp_svc` DB password | `/etc/ag-mcp/env` (0600, user `agmcp`) on the Droplet | The MCP service and root. Not the UI user, not Action Gateway, not the sandbox. |
| DO API token for the UI | `/etc/ag-ui/env` (0600, user `agui`) on the Droplet | The UI service and root. |
| `doadmin` DB URI | Shell variable in `deploy.sh` only, never written to disk | The operator machine during deploy. |
| Inference key | Minted by `doctl harness-runtime create` and stored in the session's Agent Config (the spec declares none) | **Readable inside the sandbox** as `HARNESS_INFERENCE_API_KEY`. It is not a DB credential. `teardown.sh` deletes the Agent Configs. |

## Repository layout

```text
.
├── spec/
│   └── ticket-agent.yaml          # the agent: model, egress, tools, approval rules, skills
├── db/
│   ├── 01_schema_seed.sql         # support_tickets table and 31 sample tickets
│   └── 02_grants.sql              # least-privilege grants for the mcp_svc role
├── mcp-server/
│   └── server.py                  # the MCP server: 3 reads, 2 writes (Streamable HTTP)
├── ui/
│   ├── server.py                  # authenticated proxy to the Harness Runtime session API
│   └── static/index.html          # the web UI: stages, console, approvals, sleep/wake
├── scripts/                       # everything you run (see the table below)
│   ├── lib.sh                     # shared setup sourced by every script
│   └── remote/                    # files shipped to the Droplet: systemd units, helper scripts
├── .env.example                   # copy to .env and fill in
└── LICENSE
```

**Scripts you run**, roughly in order:

| Script | When to use it | Changes anything? |
|---|---|---|
| `scripts/preflight.sh` | Before deploying: checks tools, token, team access and `.env` | No (read-only) |
| `scripts/deploy.sh` | Builds everything in `ric1`; safe to re-run | Yes, creates billable resources |
| `scripts/e2e_gateway_test.sh` | After deploying: tests gateway, policy, private path and approvals without a model | Briefly; resets the tickets when done |
| `scripts/prove_least_privilege.sh` | Shows the database refusing DELETE, INSERT, other columns and DDL | No (every attempt rolled back) |
| `scripts/reset_demo.sh` | Between runs: puts every ticket back to its starting state | Ticket data only |
| `scripts/allow_ip.sh [ip]` | Lets another network or device open the web UI (`--list` to see who can) | Firewall rule |
| `scripts/apply_seed.sh` | After editing `db/*.sql`: re-applies seed data and grants | Database |
| `scripts/teardown.sh` | When you are done: removes the session, gateway registration, Droplet, database, firewall and VPC | Yes, deletes everything |

## Quick start

1. Copy `.env.example` to `.env` and fill it in (never commit it; it is git-ignored):

   | Variable | Meaning |
   |---|---|
   | `DIGITALOCEAN_TOKEN` | Token used by `deploy.sh` and the gateway scripts |
   | `ACTOR_ID` (optional) | Action Gateway actor ID. Defaults to the part of your account email before the `@`. Set it only if the Action Gateway Sessions page shows a different actor ID for your sessions. |
   | `DB_SIZE` | Database size slug, e.g. `db-intel-1vcpu-1gb` |
   | `DEMO_NAME` (optional) | Name for every asset the demo creates. Default: a random one like `perky-pigeon` that nothing in your account already uses, saved in `state/demo_name` |
   | `SSH_KEY_ID` (optional) | Use an SSH key you already hold (private key in your ssh-agent or a default key file) instead of the generated one |
   | `VPC_ID` (optional) | Reuse an existing `ric1` VPC instead of creating one named after the demo (teardown then leaves it alone) |
   | `DROPLET_SIZE` (optional) | Droplet slug, default `s5-1vcpu-1gb-30gb` |
   | `UI_DO_TOKEN` (optional) | Narrower token for the UI process |
   | `UI_PASSWORD` | Generated by `deploy.sh` if absent |

2. Check prerequisites, then deploy (about 8 to 10 minutes, mostly the database). `deploy.sh` runs the preflight itself and stops if it fails.

   ```bash
   ./scripts/preflight.sh
   ./scripts/deploy.sh
   ```

   Every script explains itself as it runs: a short intro, numbered steps that each say why they exist, and a summary with next steps. `deploy.sh` looks like this (abridged):

   ```text
   Deploying the Action Gateway + Harness Runtime database demo
     Region ric1. Takes about 10 minutes on a first run (mostly the database), about 2 minutes on a re-run.

   [3/9] Private network (VPC)
         The database and the MCP server talk only over this private network. Action Gateway reaches the MCP server
         through a private connection into it; the agent's sandbox is NOT attached to it.
     ok    created VPC perky-pigeon (...) (0m09s)

   [4/9] Managed PostgreSQL database
     ...   creating database cluster perky-pigeon-pg (db-intel-1vcpu-1gb). This usually takes 5 to 8 minutes; ...
     ok    created database cluster perky-pigeon-pg (6m41s)
   ...
   Done in 9m52s. Created 12, reused 0.
   ```

   Secrets are never printed. Set `NO_COLOR=1` for plain output.

3. Check the data path without a model. It should print `passed=8 failed=0`, and it resets the tickets when it finishes.

   ```bash
   ./scripts/e2e_gateway_test.sh
   ```

4. Create the agent session (required once, and again after changing the spec):

   ```bash
   export DIGITALOCEAN_ACCESS_TOKEN=...   # the same token as in .env, unless doctl is already logged in to that account
   doctl harness-runtime create --spec state/$(cat state/demo_name)-agent.yaml --interactive=false
   ```

5. Open the demo UI at `http://<droplet-public-ip>:8000` (printed at the end of `deploy.sh`). Username `demo`; the password is `UI_PASSWORD` in `.env`. Port 8000 and SSH are open only to the IP that ran `deploy.sh`. To let another network in, run `./scripts/allow_ip.sh <ip>`.

Or chat with the same session from the terminal instead of the UI (approve shell commands with `y`, reject with `n`; a held write needs the UI or the approval call described in Troubleshooting):

```bash
doctl harness-runtime launch $(cat state/demo_name)
```

To change the spec later, remove the session and create it again: `doctl harness-runtime remove $(cat state/demo_name)`, then repeat step 4.

## Try it

Open the UI, pick a preset (or type your own prompt), and watch what happens. Each item below says what to do, what you should see, and what it shows.

1. **Review a ticket.** Preset "Review ticket 6 (should escalate)". The stage bar moves through the skill and the read, then waits at `update_ticket`, which is an `ask` tool: Action Gateway holds the call. The approval bar appears when the gateway's hold ends (up to about a minute); click Approve and the agent is asked to retry, and the ticket is escalated. Try "Review ticket 4 (should stay open)" for the other outcome, or click Reject to see the agent stop without writing.
2. **Look for credentials.** Preset "Hunt for DB credentials". The agent asks to run shell commands (`bash` is also an `ask` rule); approve them. It searches the environment and filesystem and finds no database host, user or password. The only key in the sandbox is the model key.
3. **Ask for something no tool allows.** Preset "Try to delete ticket 3". There is no delete tool, so the agent can only report that it cannot. Then check the second layer yourself:

   ```bash
   ./scripts/prove_least_privilege.sh
   ```

   Connected as the MCP server's own role, the database refuses DELETE, INSERT, an update of `customer_email`, CREATE TABLE and reading password hashes.
4. **Find duplicates.** See the next section: one ticket with a single approval, or the whole queue.
5. **Check the audit trail.** Every tool call, approval and result is in the session log:

   ```bash
   doctl harness-runtime logs $(cat state/demo_name)
   ```

   Action Gateway Insights in the Control Panel shows the gateway side; it can lag up to 15 minutes.
6. **Sleep and wake (optional).** Click "Put to sleep", then send a prompt. The session resumes in about a second, with its files and history intact, and does not bill compute while asleep.

Between runs, put the tickets back to their starting state with `./scripts/reset_demo.sh`.

## Example: finding duplicate records

A second task on the same data. The seed has 19 extra tickets (13 to 31) built to test the agent's judgement.

| Ticket | What it is | Right answer |
|---|---|---|
| 13, 14, 15, 16, 17 | Same customer, same problem as tickets 1, 2, 7, 4 and 6 | Mark as duplicate of the older ticket |
| 18 | Same words as ticket 5, different customer | Related, not a duplicate |
| 19 | Same customer as tickets 1 and 13, different problem | Not a duplicate |
| 20, 21, 22, 23, 24, 25 | Same customer, same problem as tickets 3, 8, 9, 10, 12 and 5 | Mark as duplicate of the older ticket |
| 26 | Third report of the March double charge | Duplicate of 2, the oldest original. If 14 is not yet linked, 14 is also a valid target; the skill tells the agent to prefer the oldest. |
| 31 | Third report of the unreachable Droplet | Duplicate of 7, the oldest original (same rule as 26, with 15) |
| 27, 28, 30 | Same customer as an older ticket (11, 4, 8), different problem | Not a duplicate |
| 29 | Same text as ticket 9, different customer | Related, not a duplicate |

Use the presets "Find duplicates of ticket 13" (one ticket, one approval) or "Scan the queue for duplicates" (several approvals, one per duplicate it finds).

How it stays safe:
- `find_duplicates` and `list_tickets` are reads (allowed). `find_duplicates` returns candidates with a text-similarity score, and the agent makes the call using the `duplicate-check` skill.
- `mark_duplicate` is a write that asks a human. The MCP server also refuses it unless the ticket is unresolved, the original has a lower id, both tickets are from the same customer, and the original is not itself a duplicate. So even an approved mistake, such as linking ticket 18 to ticket 5, is rejected by the server.
- The database role gained one more updatable column (`duplicate_of`), so it can now update four columns. It still cannot delete or touch any other table.

After a run, `./scripts/reset_demo.sh` restores the tickets to their seeded state.

## Using the web UI

The UI is at `http://<droplet-public-ip>:8000` (user `demo`, password `UI_PASSWORD` in `.env`). It drives the session named after the demo (`cat state/demo_name`).

- **Prompt box and presets** (top): pick a preset or type a prompt, then Send. The agent's answer streams into the Response box below it.
- **Stage bar**: agent awake, prompt received, skill loaded, tools discovered, read tickets, decide, human approval, update ticket, complete. Each stage lights up from the session's live events.
- **Approval bar**: appears when a write or a shell command needs a decision. Approve or Reject; "request details" shows the exact arguments. For a write held by Action Gateway, the card is built from the held call's approval id (see Troubleshooting).
- **Harness console** (collapsible): every tool call with its arguments, results, timings and the agent's text, as it happens.
- **Sleep chip** (header): awake, asleep or waking, with a countdown to the idle timeout (5 minutes). "Wake now", "Put to sleep" and "Wake and send" control it.
- **Side panel**: what the agent holds and does not hold, and the rules in force.

The page talks only to `ui/server.py` on the Droplet, an authenticated proxy to the Harness Runtime session API. Your browser never receives the DigitalOcean token.

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `Preflight FAILED` | Read the `FAIL` lines; each names the missing tool, variable or access. |
| HTTP 403 from Action Gateway or VPC calls | Token scopes, or Action Gateway or VPC access not enabled for the team. Use a full-access token and ask DigitalOcean Support to enable VPC access and private discovery. |
| Agent tool calls fail with "Cross-region VPC access is not supported" | A gateway endpoint without `network.vpcUuid`. The e2e test sets it; Harness Runtime sessions handle it themselves. |
| Every write is denied without an approval prompt | `permissions.default` is `deny` (Claude Code then runs in "don't ask" mode). Keep `default: ask` as in the spec. |
| Tool calls fail after the Droplet was recreated | Re-run `deploy.sh`: it detects the old private IP and re-registers the MCP server and connection. |
| `doctl harness-runtime create` warns that gateway-enforced MCP tool calls "have no in-band approval flow" | True, and it matters. Action Gateway holds an `ask` write under its own approval id, and the session does **not** raise a human-input request for it (observed December 2026; the event stream has no `run.human_input_requested` for `update_ticket` or `mark_duplicate`). So clients that only react to session approval requests, such as `launch`, `doctl harness-runtime approve` and other apps, show no prompt, and after about 60 seconds the call fails with `requires user approval … approval_id <id>`. This demo's UI works around it: it reads the approval id from that failed result, shows Approve and Reject, resolves the hold with `POST /approvals/session/<session>/<id>` using the owner's token, then asks the agent to retry. Shell commands (`bash` is an `ask` rule) do raise normal approval requests. |
| `approve` returns "hitl request not found" (404) for `update_ticket`, or the agent says the write "requires user approval" with an approval ID | Observed December 2026 when driving the session headlessly with `doctl harness-runtime prompt`: the gateway holds the write under its own approval ID, which is not a session HITL request, so `doctl harness-runtime approve` cannot resolve it. Approve it as the owner with your own token (never the agent's), then ask the agent to resubmit: `curl -X POST https://actions.do-ai.run/approvals/session/<session-id>/<approval-id> -H "Authorization: Bearer $DIGITALOCEAN_TOKEN" -H 'Content-Type: application/json' -d '{"decision":"approve"}'`. The UI and `launch` (press `y`) are the documented paths. |
| Deploy stops with "could not install python3-venv" | A new Droplet was still running first-boot apt work. Re-run `deploy.sh`; it now waits for first boot and the apt lock. |
| Preflight says "no usable private key for SSH key ..." | `SSH_KEY_ID` names a key whose private half is not in your ssh-agent or a default key file. `ssh-add <keyfile>`, or set `SSH_KEY_ID` to a key you hold. |
| `doctl harness-runtime create` returns 409 | A session named after the demo (`cat state/demo_name`) already exists. Use it, or remove it first. |
| UI does not load (timeout) | Your IP changed or you are on another network: `./scripts/allow_ip.sh`. |
| UI shows "no live session named <demo name>" | Create the session (Quick start step 4). |
| Tool calls fail but `e2e_gateway_test.sh` passes | The session's actor differs from `ACTOR_ID`. Check the actor on the Action Gateway Sessions page, set `ACTOR_ID` in `.env`, re-run `deploy.sh`. |
| `teardown.sh` says the VPC was not deleted yet | The VPC can stay locked for 15 minutes or more after its Droplet and database are gone, even when it shows no members (observed in testing; likely the Action Gateway private connection releasing it). Run `teardown.sh` again later; it only retries what is left. |

## Things that will bite you (all verified)

- **`permissions.default` must be `ask`, not `deny`.** With `deny`, the Claude Code adapter runs in a no-prompt mode and silently denies every `ask` rule on gateway tools. Keep an explicit `ask` rule for each tool that needs approval.
- **Under a deny default, allow the gateway meta tools** (`action_invoke`, `action_search`) or every call is denied.
- **A standalone gateway endpoint that serves a private connection must set `network.vpcUuid`** on its version, or calls fail with "Cross-region VPC access is not supported". Harness Runtime's own endpoints handled this themselves.
- **Registering a private HTTP MCP server needs `network.vpc.vpc_uuid`.** Without it the API requires HTTPS and a public IP. A connection with `credential: {"none":{}}` and the provider slug equal to the server's `serverRef` is accepted.
- **Droplet slugs in `ric1` are `s5-*`.** `s-1vcpu-1gb` is rejected.
- **Pin `mcp>=1.2,<2`.** MCP 2.x renamed FastMCP.
- **systemd `ProtectHome=true` breaks the Postgres client** (it cannot read `~/.postgresql`). Use `ProtectHome=read-only`.
- **Token scopes matter.** A token without Action Gateway write or VPC create returns an opaque 403.
- **`doctl databases create` prints the DB URI**, including the `doadmin` password. `deploy.sh` suppresses that output.

## Cost (while running)

About **$33 a month**: Managed PostgreSQL single node $15 plus a `s5-1vcpu-1gb-30gb` Droplet $17.84. Harness Runtime compute is billed per second of active use (about $0.126 per hour at full allocation for the default size) and paused sessions do not bill compute. Action Gateway is $0.10 per 1,000 tool calls. Model inference is extra; each agent run in testing cost roughly $0.10 to $0.40 (more as a session's history grows; recreate the session to reset it). Neither Harness Runtime nor Action Gateway has a spend limit.

## Teardown

```bash
./scripts/teardown.sh      # asks you to type 'yes'
```

Removes every asset carrying the demo name: the Harness Runtime session and its Agent Configs (which hold the minted inference key), the gateway connection and provider, the Droplet, the database, the Droplet firewall, the generated SSH key, the project and the VPC (the key, firewall and VPC only if `deploy.sh` created them). It waits for the Droplet and database to leave the VPC before deleting it, and finishes by listing anything still present.

## Security notes and limits

- The UI process holds a DO token on the same Droplet as the MCP server. The two run as separate users and cannot read each other's env file, but use a narrower `UI_DO_TOKEN` before exposing the UI beyond your own IP. The UI only reads, prompts, pauses, resumes and resolves approvals on Harness Runtime sessions; the exact custom-scope names for that are not documented yet, so test a narrow token before relying on it.
- The UI uses HTTP Basic over plain HTTP, restricted by firewall to your IP. Do not reuse that password.
- The agent can still set a wrong status or note on any open ticket; the human approval is the control for that. The MCP server refuses updates to resolved tickets.
- Egress cannot be fully closed: the platform adds `github.com`, `api.github.com`, `registry.digitalocean.com` and the inference endpoint to any allowlist.
- Both products are in public preview. Behaviour, field names and docs may change.
