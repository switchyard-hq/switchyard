# Switchyard

**A self-hosted LLM traffic control plane.** Switchyard sits between your applications and LLM providers (Google Gemini first, any other provider by config). It gives every team its own API key, rate limit and monthly budget, and fails over between providers and keys without the application noticing. It also reports exactly what each team spends.

[![Quality checks](https://github.com/switchyard-hq/switchyard-platform/actions/workflows/quality-checks.yml/badge.svg)](https://github.com/switchyard-hq/switchyard-platform/actions/workflows/quality-checks.yml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)

> **Status:** feature-complete for its first release, and split into services: four at its core, and two optional ones that answer from company files and run AI agents. Every feature below is proven by a scenario test in the service that owns it. See the [roadmap](#roadmap) for what comes next.

**Owner:** [@hammadallauddin](https://github.com/hammadallauddin)

This repo, `switchyard-platform`, is where to start. It holds what the services share: the contracts between them, the local stack that runs them together (Compose, the nginx edge, PostgreSQL, Kafka, Valkey, Prometheus, Loki, Tempo and Grafana), the acceptance tests that call the whole system through the edge, and the ops scripts. Each service lives in its own repo and builds, tests and ships on its own.

## Architecture

```text
                     ┌───────────── edge (nginx, :8080) ─────────────┐
 apps        /v1/ ──▶│──▶ llm-gateway ×2                              │
 operators /admin/ ─▶│──▶ team-manager (teams, keys, sign-in)         │
                     │──▶ usage-ledger (spend, reports, last use)     │
 browser /console/ ─▶│──▶ admin-console                               │
                     └────────────────────────────────────────────────┘

 llm-gateway ── GET /internal/v1/key-snapshot ───────────▶ team-manager ──▶ PostgreSQL (team_manager)
 llm-gateway ── GET /internal/v1/teams/{id}/month-spend ─▶ usage-ledger ──▶ PostgreSQL (usage_ledger)
 llm-gateway ──▶ Valkey (rate-limit buckets, budget counters)
 llm-gateway ── Kafka switchyard.usage.v1 ───────────────▶ usage-ledger
 team-manager ─ Kafka switchyard.tenancy.v1 (outbox) ────▶ llm-gateway (reload keys now)
 usage-ledger ── POST /internal/v1/session-check ────────▶ team-manager (who is signed in)
```

The two optional services sit behind the same edge (`/v1/knowledge/`, `/v1/agents/`) and build on the core:

```text
 knowledge-base ──▶ llm-gateway (model calls), team-manager (keys, sessions), Qdrant, PostgreSQL, S3 and SQS
 agent-runner ────▶ knowledge-base (searches), llm-gateway (model calls), team-manager (keys, sessions), PostgreSQL
```

Calls between the services go one way only: agent-runner → knowledge-base → llm-gateway → usage-ledger → team-manager. A service may skip steps, but none calls back up, so there is no cycle. Keep it that way: what a lower service has to tell a higher one goes out as an event.

| Repo | What it owns | Talks to |
|---|---|---|
| [llm-gateway](https://github.com/switchyard-hq/llm-gateway) | `/v1/chat/completions`: team keys, rate limits, budgets, the model chain with retries, fallback and breakers; a usage event per call | team-manager and usage-ledger (internal APIs), Valkey, Kafka |
| [team-manager](https://github.com/switchyard-hq/team-manager) | teams, their limits and budgets, API keys (hashed), the people who may use the console and their sign-in, the audit log; the admin API for them | its PostgreSQL database; Kafka (tenancy events, through an outbox) |
| [usage-ledger](https://github.com/switchyard-hq/usage-ledger) | every usage event, once each; daily totals; spend reports and keys' last use; each team's month-to-date spend | team-manager (internal API); its PostgreSQL database; Kafka (reads usage events) |
| [admin-console](https://github.com/switchyard-hq/admin-console) | the operator's web app (React) | the admin APIs, through the edge |
| [knowledge-base](https://github.com/switchyard-hq/knowledge-base) (optional) | `/v1/knowledge/query`: answers from files dropped in an S3 folder, with checked sources; pay and personal data kept out | llm-gateway, for the team that asked; team-manager (internal APIs); Qdrant; its PostgreSQL database; S3 and SQS |
| [agent-runner](https://github.com/switchyard-hq/agent-runner) (optional, needs the knowledge base) | `/v1/agents/runs`: AI agents that research a goal in the company's files and draft a ticket with its sources, created in your ticket system once a person approves it; runs survive a crash and have limits | llm-gateway and knowledge-base, for the team that asked; team-manager (internal APIs); its PostgreSQL database |
| [go-service-kit](https://github.com/hammadallauddin/go-service-kit) | the Go library the three Go services run on: start-up and shutdown, config, logs, traces, metrics, servers, Kafka, PostgreSQL, calls between services; kept outside this organisation, because other products use it too | — |
| switchyard-platform (this repo) | the contracts, the local stack, the acceptance tests, ops scripts | — |

The services talk only through the contracts in [`contracts/`](contracts/README.md): two Kafka events and four internal HTTP APIs, behind a shared service token. Each owns its data, and no service reads another's database. The edge answers 404 for `/internal/`.

## Why Switchyard

Kestrel Commerce, a mid-sized online retailer, runs three teams on Gemini:

- **support-assist**: a customer-support copilot.
- **catalog-search**: query rewriting for product search.
- **insights**: nightly review summaries.

Every team calls Gemini directly with shared keys, and that causes real problems:

| | Pain point |
|---|---|
| P1 | When a key hits its quota, the support copilot fails in front of customers. |
| P2 | A runaway batch job can spend a month's budget overnight, and nobody notices until the invoice. |
| P3 | One team's traffic spike starves the others on the same key. |
| P4 | Revoking a leaked key means redeploying every service. |
| P5 | Finance can't see what each team spends. |
| P6 | Switching or adding a provider means changing application code. |
| P7 | When a provider is down, every app hangs or errors in its own way. |

Switchyard fixes these in one place, without changing how applications call the API: they keep using any OpenAI-compatible SDK.

## Features

Each feature is proven by an end-to-end scenario test in the service that owns it. The tests run against the real service, PostgreSQL, Kafka and Valkey, with fakes for the provider and the other services:

| Feature | Fixes | Scenario test |
|---|---|---|
| Automatic failover across keys and providers | P1, P7 | llm-gateway `TestScenario_S1_QuotaFallsBackWithoutClientErrors` |
| Per-team monthly budgets, enforced before each call | P2 | llm-gateway `TestScenario_S2_RunawayJobStoppedAtBudget` |
| Per-team rate limits | P3 | llm-gateway `TestScenario_S3_NoisyNeighbourIsolated` |
| Instant key revocation across all gateways | P4 | llm-gateway `TestScenario_S4_KeyRevokedAcrossReplicas` |
| Clean errors when a stream breaks mid-answer | P7 | llm-gateway `TestScenario_S5_MidStreamFailureEndsCleanly` |
| A model chain per request, picked by alias (`fast`, `smart`), with budgets held at its prices | P2, P6 | llm-gateway `TestE2E_TheModelNamesTheChain`, `TestE2E_TheBudgetCheckUsesTheNamedChain` |
| Tool calling, the same on every provider and after a failover | P6, P7 | llm-gateway `TestE2E_ToolCallingOnEveryProvider`, `TestE2E_ToolCallingSurvivesFailover` |
| Spend reports by team, model and day | P5 | usage-ledger `TestSpendReports_FinanceSeesEveryCallOnce` |
| Answers from company files, sources checked, pay and personal data removed | | knowledge-base `test_an_uploaded_file_answers_with_its_source`, `test_a_planted_salary_reaches_nothing` |
| A goal turned into a drafted ticket by agents, going on after a crash | | agent-runner `test_a_goal_becomes_a_ticket_with_its_sources`, `test_a_killed_workers_run_is_finished_by_another` |
| Agents that plan with what the team researched before, and never with another team's | | agent-runner `test_a_run_is_told_of_the_teams_similar_ones`, `test_a_team_never_recalls_another_teams_runs` |
| No ticket created without a named person's approval, whatever a file or a model says | | agent-runner `test_an_approved_ticket_is_created_as_it_was_shown`, `test_no_text_can_approve_a_ticket` |
| New providers by config (factory pattern) | P6 | llm-gateway `TestScenario_S7_NewProviderByConfig` |
| Bounded failure when every provider is down | P7 | llm-gateway `TestScenario_S8_AllProvidersDown502` |

The failure modes around them are tested too:

- Valkey down: `TestScenario_ValkeyOutageBudgetDegraded`.
- A replica stopped with calls in flight: `TestScenario_GracefulShutdownDropsNothing`.
- Keys that expire: `TestScenario_ExpiredKeyRejected`.
- team-manager down: `TestTeamKeys_LastSnapshotServesWhileTeamManagerIsDown`.
- usage-ledger down: `TestBudget_DegradedWhileUsageLedgerIsDown`.

This repo's acceptance tests then call the assembled system through the edge.

## Getting started

You need Docker (Docker Desktop on Windows and macOS), `git` and `make` (Windows: `winget install ezwinports.make`, or WSL). The stack builds each service from its repo, so clone them side by side:

```sh
mkdir switchyard-hq && cd switchyard-hq
git clone https://github.com/switchyard-hq/switchyard-platform.git
cd switchyard-platform
make repos     # clones llm-gateway, team-manager, usage-ledger, admin-console, knowledge-base and agent-runner beside this repo
```

`make repos` also pulls those already cloned. To build from somewhere else, set `SWITCHYARD_REPOS` to the folder that holds them (an absolute path).

```sh
# No Gemini key: the mock provider answers every prompt the same way.
make up-mock-llm

# Or with Gemini: .env (git-ignored) holds GEMINI_API_KEY=<your key>;
# Gemini's free tier is enough.
make up        # make down stops either
```

Run `make down` when you are done. After a restart of Docker or the computer the stack stays stopped until the next `make up`; a container that crashes still restarts by itself.

Either brings up:

- the edge on :8080 (the console at `/console/`);
- two gateway replicas, team-manager and usage-ledger;
- PostgreSQL, Kafka and Valkey;
- Grafana on :3000.

Passwords, the admin token and the service token are generated into `deploy/secrets/`.

Create a team and a key with the admin API, then call the gateway like the OpenAI API (the `model` field is optional: see [Choosing a model](#choosing-a-model)):

```sh
ADMIN="Authorization: Bearer $(cat deploy/secrets/admin_token)"
TEAM=$(curl -s localhost:8080/admin/v1/teams -H "$ADMIN" \
  -d '{"slug":"demo","name":"Demo","rps":5,"burst":10,"budget_micros":5000000}' | sed 's/.*"id":"\([^"]*\)".*/\1/')
KEY=$(curl -s localhost:8080/admin/v1/teams/$TEAM/keys -H "$ADMIN" -d '{"name":"laptop"}' \
  | sed 's/.*"key":"\([^"]*\)".*/\1/')
curl localhost:8080/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -d '{"messages":[{"role":"user","content":"Hello!"}]}'
```

A new key works within about a second: team-manager publishes a tenancy event, and each gateway replica reloads its key snapshot.

Two more variants of the stack:

```sh
make up-local-llm   # Ollama first in the chain (a small local model), Gemini behind it
make up-tls         # TLS at the edge on https://localhost:8443 (mkcert if installed, else self-signed)
make up-knowledge-base   # adds the knowledge base to the running stack; about 1 GB of memory
make upload-knowledge FILE=handbook.md TO=shared   # or TO=teams/<team-slug>
make up-agent-runner     # adds the agent runner, and the knowledge base if it is not running
```

> **Upgrading a stack from before the split?** PostgreSQL creates the per-service databases only on an empty volume. Drop the old volumes once: `docker compose -f deploy/compose.yaml down -v`, then `make up`. This deletes the old data; back it up first if you need it.

### Having agents write a ticket

With the agent runner added, hand in a goal. `create_ticket` is optional; without it the ticket is only drafted:

```sh
curl localhost:8080/v1/agents/runs -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"goal":"Find out why refunds take so long","create_ticket":true}'
curl localhost:8080/v1/agents/runs/<id> -H "Authorization: Bearer $KEY"   # until status is waiting_approval
```

Then sign in to the console as an approver or admin, open **Approvals**, and approve the ticket. The local stack shows it at the run's `ticket_url`; to use your own ticket system, see [Connecting a ticket system](https://github.com/switchyard-hq/agent-runner#connecting-a-ticket-system). Approvers see the tickets of every team.

**Agent runs** in the console lists what agents did for every team and who decided. A team lists its own with `GET /v1/agents/runs`, and deletes one with `DELETE /v1/agents/runs/<id>`: agents then no longer plan with it either. Runs are also deleted 90 days after they ended; who decided about a ticket stays on record ([Memory](https://github.com/switchyard-hq/agent-runner#memory)).

### Choosing a model

An app picks a model chain by sending its alias as `model`. The shipped profiles have two, `fast` (cheap, for simple work such as tagging or rewording) and `smart` (a stronger model, for work such as analysis or debugging):

```sh
curl localhost:8080/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -d '{"model":"smart","messages":[{"role":"user","content":"Find the bug in this code: ..."}]}'
```

No `model`, or a name that is no alias, takes the default chain, so an OpenAI client works with whatever model name it sends. The app decides; the gateway does not judge how hard a prompt is. Each call is held against the team's budget and charged at the prices of the chain it chose. Add or change aliases under `model_aliases` in [llm-gateway's config](https://github.com/switchyard-hq/llm-gateway#model-chains-and-aliases).

### Letting the model call your functions

An app can offer its own functions in `tools`, in OpenAI's format. The model then asks for a call, the app runs it and sends the result back, and the model answers. The gateway passes the calls on and runs nothing itself. It works the same whichever provider answers, whole or streamed:

```sh
curl localhost:8080/v1/chat/completions -H "Authorization: Bearer $KEY" \
  -d '{"messages":[{"role":"user","content":"Do I need a coat in Paris?"}],
       "tools":[{"type":"function","function":{"name":"get_weather","description":"Current weather in a city.",
         "parameters":{"type":"object","properties":{"city":{"type":"string"}}}}}]}'
```

The answer has `"finish_reason": "tool_calls"`. How to send the result back, and what is refused: [llm-gateway's README](https://github.com/switchyard-hq/llm-gateway#tool-calling).

### Demo: failover

With `make up-local-llm` running, `scripts/demo/failover.sh` calls the gateway, stops Ollama, calls again, and starts it:

```text
1. Ollama up     : answered by ollama in 1s
2. Ollama stopped: answered by gemini in 9s
3. Ollama back   : answered by ollama in 3s
```

The client sends the same request every time and never sees an error; the `X-Switchyard-Provider` header says who answered. The second call is slower because it first tries Ollama, which is gone, before the chain moves on to Gemini.

### What a call goes through

1. **Key**: the gateway hashes the bearer key and looks it up in its in-memory snapshot of team-manager's active keys. It answers 401 if the key is unknown, revoked or expired, and 503 before its first load.
2. **Rate limit**: the team's token bucket in Valkey, shared by every replica (429 with `Retry-After`). If Valkey is down, calls are let through.
3. **Budget**: the call's worst-case cost (the costliest entry of the chain it takes, at its output limit) is reserved against the team's month in Valkey (429 `budget_exceeded`).
   - A month counter missing from Valkey is first seeded from usage-ledger's record of the month.
   - If Valkey is down, each replica may spend its share of what was left. When nothing is known about the team, the call gets 503 `budget_unavailable`.
4. **Route**: the model chain the request's `model` names, or the default one, with retries, fallback and circuit breakers.
5. **Settle**: the reservation becomes the real cost of the entry that answered.
   - A stream settles when it ends; a broken stream is charged for what was delivered.
   - A usage event goes to Kafka topic `switchyard.usage.v1` ([contract](contracts/events/usage-event.v1.json)).
6. **Ledger**: usage-ledger, as the Kafka consumer group `switchyard-ledger`, stores each event in its database and adds it to the team's daily totals. A redelivered event, known by its `event_id`, is ignored.

### Spend reports

usage-ledger answers these through the edge. It records a call a moment after the call ends:

```sh
curl "localhost:8080/admin/v1/spend/month-to-date?team=$TEAM" -H "$ADMIN"                  # this month, or &month=2026-12
curl "localhost:8080/admin/v1/reports/spend?from=2026-12-01&to=2026-12-31&group_by=model" -H "$ADMIN"  # or team, day
curl localhost:8080/admin/v1/keys/last-used -H "$ADMIN"
```

Raw usage events are kept for `retention.keep` (90 days) and deleted daily; the daily totals are kept for good.

### The admin console

<http://localhost:8080/console/>. Create an account and sign in once an admin has let you in, or use the admin token (`deploy/secrets/admin_token`), which lets the first people in.

- **Overview**: this month's spend, requests and tokens, and each team's spend against its budget, flagged over 80% and over budget.
- **Teams**: create a team; open one to change its rate limit and budget, archive it, and issue and revoke its keys. A new key is shown once, with a copy button; the console never stores it.
- **Reports**: spend and tokens per team, model or day over any period, with a total row.
- **Files**: the knowledge base's files, their state and why one is refused, with a button to have one checked again. Without the knowledge base, the page says it is not running.
- **People**: let in who signed up, and set everyone's role. Members and approvers can look at everything; only admins can change anything.

#### Accounts

1. Open the console, choose *Create an account*, and enter your email and a password of 12 characters or more.
2. Choose *Use the admin token*, open *People*, and let yourself in as an admin. From then on, you let in everyone else there and choose what each may do.

- **Check before letting someone in.** No email is sent, so nothing proves an address belongs to whoever signed up with it.
- **Forgotten password:** make the person a *Password link* on the *People* page and send it to them privately. It works once, for 24 hours.
- The audit log names the person behind each change. A new role, or removing someone, counts from their next request, in every service.

When browsers reach the edge at another address, put it in `.env` as `SWITCHYARD_PUBLIC_URL=https://switchyard.example.com`. Use HTTPS anywhere but on your own computer: people type passwords.

The console's own repo explains how to work on it with live reload against this stack.

### Routes at the edge

| Path | Service |
|---|---|
| `/v1/`, `/health`, `/ready`, `/docs`, `/openapi.yaml` | llm-gateway (its API docs are at <http://localhost:8080/docs>) |
| `/admin/v1/spend/`, `/admin/v1/reports/`, `/admin/v1/keys/last-used` | usage-ledger |
| the rest of `/admin/` (teams, keys, people, signing up and in) | team-manager |
| `/v1/knowledge/`, `/admin/v1/knowledge/` | knowledge-base (503 while it is not running) |
| `/v1/agents/`, `/admin/v1/agents/` | agent-runner (503 while it is not running) |
| `/console/` | admin-console |
| `/internal/`, `/metrics` | nobody: 404 at the edge |

The edge also rate-limits each client address: 50 calls a second on `/v1/` and 10 on `/admin/`, with bursts.

### Backup and restore

While the stack runs, it backs up each service's database once a day to `backups/daily/` and keeps the newest 14 of each. They are on the same computer as the data, so **copy `backups/` to another one** to survive a broken disk. The files hold email addresses and password hashes: keep them private.

Make one by hand before a risky change, and restore either kind the same way. `backup.sh` leaves older backups alone:

```sh
scripts/ops/backup.sh      # backups/<database>-<UTC>.dump: team_manager, usage_ledger and agent_runner
docker compose -f deploy/compose.yaml stop team-manager    # no writes during the restore
scripts/ops/restore.sh backups/team_manager-20261227T141054Z.dump
docker compose -f deploy/compose.yaml start team-manager
```

The restore replaces that database's contents in one transaction. For usage-ledger, stop and start `usage-ledger` instead.

For the agent runner, stop and start `agent-runner-api` and `agent-runner-worker`, with `-f deploy/compose.yaml -f deploy/compose.agent-runner.yaml`.

**The knowledge base has no database backup:** its passages and file records are rebuilt from the files in its bucket, so the bucket is what to back up. In AWS, versioning does that ([the AWS guide](docs/aws-knowledge-base.md)); the local emulator keeps files in memory only. `make check-knowledge` has every file processed again, and files stay searchable meanwhile. It also takes out every file the bucket no longer holds: after `make down`, upload your files again first. If its database is lost, delete Qdrant's data too, or old text could stay in it:

```sh
compose="docker compose -f deploy/compose.yaml -f deploy/compose.knowledge-base.yaml"
$compose rm --stop --force knowledge-base-api knowledge-base-worker qdrant
docker volume rm switchyard_qdrant-data
make up-knowledge-base check-knowledge
```

**A new PostgreSQL major version** (18 to 19 came in `8bbcc24`) cannot open the old version's files, so its data moves by dump and restore:

```sh
git switch --detach 8bbcc24~1         # the stack as it was, on PostgreSQL 18
make up && scripts/ops/backup.sh      # one dump per database
docker compose -f deploy/compose.yaml down -v
git switch main && make up            # PostgreSQL 19, empty databases
docker compose -f deploy/compose.yaml stop team-manager usage-ledger
scripts/ops/restore.sh backups/team_manager-<UTC>.dump
scripts/ops/restore.sh backups/usage_ledger-<UTC>.dump
docker compose -f deploy/compose.yaml start team-manager usage-ledger
```

Without data worth keeping, `docker compose -f deploy/compose.yaml down -v` and `make up` is enough.

### Configuration

Each service has one config file per profile in its own repo, `resources/config/configuration-<profile>.yaml`:

- `local` runs this stack.
- llm-gateway also has `local-llm` and `mock-llm` profiles for the stack's variants.

Each file says at the top which environment it is for, and rejects unknown keys. A config file names the environment variable that holds each secret, never the secret.

### Secrets

Secrets never go in config files, images or git. Each service reads them at startup from the environment variables its config names, or from the files `<NAME>_FILE` points to.

| Secret | Used by | Local source |
|---|---|---|
| `GEMINI_API_KEY` | llm-gateway | the git-ignored `.env` (not needed with `make up-mock-llm`) |
| admin token | team-manager, usage-ledger, knowledge-base | `deploy/secrets/admin_token` |
| service token (internal APIs) | the three Go services, knowledge-base, agent-runner | `deploy/secrets/service_token` |
| database URLs, one role each | team-manager, usage-ledger, knowledge-base, agent-runner | `deploy/secrets/<service>_database_url` |
| ticket system's address and token | agent-runner | `TICKET_WEBHOOK_URL` and `TICKET_WEBHOOK_TOKEN` in `.env`; without them, a local stand-in |
| Qdrant key | knowledge-base, Qdrant | `deploy/secrets/qdrant_api_key` |
| Valkey password, and its ACL with only a hash | llm-gateway, Valkey | `deploy/secrets/valkey_password`, `valkey_users.acl` |

`make secrets` (run by every `make up*`) generates the files in the git-ignored `deploy/secrets/` and mounts them as Compose secrets. In CI they come from GitHub Actions secrets. Deployed environments will use the platform's secret store.

## Observability

The local stack runs Prometheus, Loki, Tempo and Grafana next to the services, with no collector, and keeps seven days of each signal:

- Each service sends traces and logs over OTLP straight to Tempo and Loki, as its own `service.name`.
- Prometheus scrapes `/metrics` from every replica of every service (one job per service) and from the exporters: PostgreSQL, Valkey, Kafka and cAdvisor. With the knowledge base, it also scrapes its two processes and Qdrant; with the agent runner, its two. Those two services send no traces or logs yet: read their logs with `docker compose logs`.

| What | Where |
|---|---|
| Grafana: dashboards, Explore, alerts | <http://localhost:3000>: user `admin`, password in `deploy/secrets/grafana_admin_password` |
| Prometheus | <http://localhost:9090> |
| `/metrics` | each service's API port, inside the network only (the edge answers 404) |
| pprof | each service's `server.debug_port` (6060), inside the network only (below) |

**Dashboards** (folder *Switchyard*):

| Dashboard | Shows |
|---|---|
| overview | SLOs, traffic, replicas up per service, warnings and errors from every service's logs |
| gateway | calls by team, provider latency and attempts, fallbacks, breakers, tokens, spend, refusals |
| control plane | team-manager's admin API and outbox, and the gateways' key snapshots |
| ledger | usage-ledger's consumer lag, stored events, store time, retention |
| knowledge base | files waiting, processed, refused and failed; questions, and where their time goes; Qdrant |
| agents | runs open, stuck, at work and waiting for a person; how they ended; steps; the agent runner's API |
| infrastructure | containers, PostgreSQL, Valkey, Kafka, each service's Go runtime |

**Following one request.** Every signal carries the trace ID, and a trace crosses services:

- A dot (exemplar) on a latency panel opens that request's trace in Tempo.
- The trace shows the gateway's request span and each provider attempt. It continues across Kafka into usage-ledger storing the usage event (`process switchyard.usage.v1`).
- From a span, *Logs for this span* opens its log lines in Loki. A log line's *Open trace* goes back.
- No span or log line holds prompt or completion text.

**Metrics.** All are prefixed `switchyard_`. Every service exports `http_requests_total{route,method,status}`, `http_request_duration_seconds` and `inflight_requests`, and select by `job` for one service. The rest:

| Service | Metrics |
|---|---|
| llm-gateway | `gateway_overhead_seconds`, `requests_total{team,provider,model,status}`, `request_duration_seconds{provider}`, `tokens_total`, `provider_attempts_total{provider,outcome}`, `fallbacks_total`, `breaker_state{provider}`, `ratelimit_rejections_total`, `ratelimit_errors_total`, `budget_rejections_total{team,reason}`, `budget_used_ratio{team}`, `budget_degraded`, `policy_active_keys`, `policy_snapshot_age_seconds`, `usage_events_dropped_total` |
| team-manager | `outbox_events_published_total`, `outbox_publish_failures_total`, `admin_auth_failures_total` |
| usage-ledger | `cost_micros_total{team,provider}`, `ledger_events_total{result}`, `ledger_store_errors_total`, `ledger_store_duration_seconds`, `ledger_retention_deleted_total`, `ledger_retention_runs_total{result}`, `admin_auth_failures_total` |
| knowledge-base | `knowledge_queue_messages{state}`, `knowledge_queue_up`, `knowledge_files{status}`, `knowledge_file_duration_seconds{result}`, `knowledge_questions_total{result}`, `knowledge_search_duration_seconds`, `knowledge_model_duration_seconds`, `policy_snapshot_age_seconds` |
| agent-runner | `agent_open_runs{status}`, `agent_runs_ended_total{result}`, `agent_steps_total{action}`, `agent_runs_handed_back_total`, `policy_snapshot_age_seconds` |

Kafka consumer lag comes from kafka-exporter (`kafka_consumergroup_lag{consumergroup="switchyard-ledger"}`). Recording rules in `deploy/prometheus/rules/` precompute what dashboards and alerts read.

**SLOs**, over 30 days, on `POST /v1/chat/completions`:

| SLO | Objective | Bad event |
|---|---|---|
| Availability | 99.9% | an answer with a 5xx status (a 429 from a rate limit or budget is a good answer) |
| Gateway overhead | 99% | a served request that spent over 10ms in the gateway itself |

Each SLO is alerted on by burn rate, how fast the error budget is being spent:

- A burn rate above 14.4 over both 1h and 5m pages: the month's budget would be gone in 2 days.
- Above 6 over both 6h and 30m warns.

`make check-observability` unit-tests these rules with promtool.

**Alerts** are Grafana's (`deploy/grafana/provisioning/alerting/`). Each links its runbook below:

- the SLO burns;
- a service replica down, or a container restarting;
- a service's route failing, or a Kafka consumer stuck (go-service-kit's alerts, in `deploy/prometheus/rules/service-alerts.yml`);
- an open provider breaker;
- a team at 80% and at 100% of its budget;
- the budget store degraded, or usage events dropped;
- ledger lag, or ledger store errors;
- outbox publish failures, or a stale key snapshot;
- admin login failures;
- failed retention;
- the knowledge base's queue stuck or unreadable, files that failed for good, or questions failing;
- PostgreSQL, Valkey, Kafka or Qdrant down.

They all go to one webhook:

```sh
ALERT_WEBHOOK_URL=https://hooks.example.com/... make up   # Slack, PagerDuty, Opsgenie and most chat tools take a webhook
```

Without it, alerts still show under *Alerting* in Grafana, and sending them fails.

**Profiling.** pprof is on each service's `server.debug_port`, never published. From the Compose network, with the service's name:

```sh
MSYS_NO_PATHCONV=1 docker run --rm --network switchyard_default -v "$PWD:/out" curlimages/curl:8.24.0 \
  -so /out/heap.pprof http://llm-gateway:6060/debug/pprof/heap
go tool pprof -http=:8081 heap.pprof
```

## Runbooks

Each alert links here. Open the dashboard named in each runbook, then use traces and logs to go from the symptom to the cause. Commands assume the local stack (`docker compose -f deploy/compose.yaml ...`, shortened to `compose`). In Loki, `{service_name="llm-gateway"}` selects one service's logs.

### Switchyard down

A replica of llm-gateway, team-manager, usage-ledger, the knowledge base or the agent runner has not answered Prometheus for 2 minutes. The alert names the service (`job`). The other gateway replica keeps serving.

1. Run `compose ps <service>` and `compose logs --tail=100 <service>`. Look for:
   - a crash;
   - a config error (each service logs which file it loaded and why it stopped);
   - an out-of-memory kill (memory on the *infrastructure* dashboard against its `mem_limit`).
2. A service that runs but is not ready answers `GET /ready` with 503:
   - team-manager and usage-ledger until their database is reachable ([Dependency down](#dependency-down));
   - a gateway until it has loaded its first key snapshot from team-manager.
3. Fix the cause, then `compose up -d <service>`.

### Service alert

An alert of go-service-kit, which holds for any service: `ServerErrors` (over 5% of a route's requests fail; the alert names `job` and `route`) or `ConsumerStalled` (messages wait and none is finished; it names `consumergroup` and `topic`).

1. Follow the alert's entry in [go-service-kit's Alerts](https://github.com/hammadallauddin/go-service-kit#alerts).
2. If several services fail at once, start with what they share ([Dependency down](#dependency-down)).

### Error budget burn

Too many chat requests end in a 5xx. Fast burn pages, slow burn warns.

1. *Overview*: which status codes. *Gateway*: attempts by provider and outcome, and breaker states.
2. Open a failing request's trace from a latency exemplar, or search Tempo for `{ status = error }`. Each attempt's `error.type` holds the provider's status, `timeout` or `_OTHER`.
3. Usual causes:
   - Every chain entry failing: a provider outage or an exhausted quota. Add or reorder entries in the gateway's chains (`model:` and `model_aliases:`).
   - `budget_unavailable` while Valkey or usage-ledger is down ([Budget store degraded](#budget-store-degraded)).
   - A new replica that has no key snapshot yet because team-manager is down.

### Gateway overhead

Too many served requests spend over 10ms in the gateway itself (key check, rate limit, budget, encoding), not counting the provider's time.

1. *Gateway*: overhead p50 and p99. Open a slow one's trace: the request span minus its attempt spans is the overhead.
2. Valkey is on the path of every call (rate limit and budget). Check its latency and memory on *infrastructure*.
3. Look for CPU throttling (CPU against the limit of 1 per replica) or long GC pauses (*infrastructure*, Go runtime). Add a replica, or raise the CPU limit.

### Container restarting

A container restarted at least twice in 15 minutes. Every container that fails restarts by itself, so a crash loop shows up here, not as a stopped container.

1. `compose ps` shows which one, and `compose logs --tail=200 <service>` shows why it exits. For an out-of-memory kill, compare memory on *infrastructure* with the service's `mem_limit`.
2. Fix the cause. For a Switchyard service, that is usually a config error or a missing secret at startup. For `postgres-backup`, the daily backup failed: often a full disk, or PostgreSQL is down.

### Team budget nearly spent

A team has spent or reserved over 80% of its monthly budget. This is an early warning for its owners: calls still work.

1. *Gateway*: budget used by team, and spend per hour by team, show how fast it is going. `GET /admin/v1/spend/month-to-date?team=<id>` gives the exact figure.
2. If the spending is expected, raise the budget with `PATCH /admin/v1/teams/{id}`. Otherwise find the caller from the team's keys (`GET /admin/v1/keys/last-used`).

### Team budget spent

A team has reached its monthly budget. Its calls are refused with 429 `budget_exceeded` until the month ends (UTC) or its budget is raised.

1. As in [Team budget nearly spent](#team-budget-nearly-spent). A raised budget applies once the gateways reload the team's keys, within about a second.

### Provider breaker open

A provider instance's breaker has been open for over a minute: it failed 5 calls in a row with retryable errors, so its traffic goes to the next chain entry. Every 30 seconds one trial call is let through.

1. *Gateway*: that provider's attempts by outcome. In its attempt spans, `error.type` 429 means quota and 5xx means the provider is failing.
2. Check the provider's status page, and the key's quota (Gemini's free tier runs out).
3. It closes by itself after a successful trial. If it stays open, rotate the key or move the entry down the chain.

### Budget store degraded

A gateway replica cannot reach Valkey, or cannot seed a team's month from usage-ledger:

- Rate limits let calls through.
- Budgets are enforced from the replica's share of what each team had left.
- A team whose spend is unknown is refused with 503 `budget_unavailable`.

1. Check Valkey ([Dependency down](#dependency-down)): `compose ps valkey`, `compose logs valkey`. Then check usage-ledger: `compose ps usage-ledger`.
2. Once both are back, the replicas use them again on the next call.

### Usage events dropped

Usage events did not reach Kafka. Either the gateway's buffer was full (an error log line), or an event was invalid (a warning). Dropped calls are missing from the ledger and spend reports, though their cost was charged to the team's budget in Valkey.

1. Check Kafka first ([Dependency down](#dependency-down)). In Loki: `{service_name="llm-gateway"} |= "usage event dropped"` gives each drop with its request ID.
2. Dropped events cannot be replayed. Note the time range for whoever reads that month's reports.

### Ledger lag

usage-ledger has been over 1,000 usage events behind for 5 minutes. Spend reports lag behind real use. Budgets do not, because the gateways enforce them in Valkey.

1. *Ledger*: store errors and store duration. A failing store retries the same event, and the lag grows ([Ledger store errors](#ledger-store-errors)).
2. No store errors but still behind: a traffic spike. Add usage-ledger replicas; the topic's 3 partitions allow up to 3 consumers.

### Ledger store errors

usage-ledger cannot write usage events to its database. It retries each event with backoff and never skips one, so nothing is lost while it waits.

1. Check PostgreSQL ([Dependency down](#dependency-down)), and connections and transactions on *infrastructure*.
2. In Loki: `{service_name="usage-ledger"} |= "message not handled"` gives the error.

### Outbox publish failures

team-manager's events (team and key changes) are not reaching Kafka. They stay in its outbox table and are retried, so none are lost. Gateways still reload keys every 30 seconds, so changes take effect within that time instead of about a second.

1. Check Kafka ([Dependency down](#dependency-down)). The relay resumes by itself.

### Key snapshot stale

A gateway replica has not reloaded its team keys for over 2 minutes. It reloads on every tenancy event and every 30 seconds. Meanwhile it keeps serving its last snapshot, so **keys revoked since then still work on that replica**.

1. In Loki: `{service_name="llm-gateway"} |= "access snapshot reload failed"` gives the error. Usually team-manager is down or its database is (`compose ps team-manager`), or the service tokens differ.
2. If a revocation must take effect now, stop that replica until it can reload.

### Admin auth failures

Over 20 failed admin logins in 5 minutes: a misconfigured client, or someone guessing the token. Each client IP is locked out after `admin_api.max_failures` failures, and every failure is audited.

1. In Loki: `{service_name=~"team-manager|usage-ledger"} |= "admin login failed"` gives the `client_ip`.
2. A known client: fix its token. Otherwise, block the address at the edge and rotate the admin token:
   - Replace `deploy/secrets/admin_token`.
   - Run `compose up -d --force-recreate team-manager usage-ledger`.

### Retention failed

usage-ledger's daily deletion of raw usage events older than `retention.keep` failed. Nothing is lost; old events just stay longer.

1. In Loki: `{service_name="usage-ledger"} |= "usage retention failed"` gives the error. Usually PostgreSQL.
2. It runs again at the next interval and when the service starts.

### Knowledge queue stuck

Changed files wait in the queue, and for 10 minutes none got done. Questions are still answered, but from the files as they were: **a file deleted because it should not be there can still be found.** A long queue that moves does not raise this.

1. Open the *knowledge base* dashboard. *Files processed / min* shows which case it is:
   - **Nothing at all:** the worker is down or hangs. Run `compose ps -a knowledge-base-worker` and `compose logs --tail=100 knowledge-base-worker`, fix what it says, then `compose up -d knowledge-base-worker`.
   - **Only `failed`:** the worker runs but every file breaks. The log names the error; usually PostgreSQL, Qdrant or S3 is down ([Dependency down](#dependency-down)).
   - **Neither, and one file is being processed:** a text file of many megabytes can take over 10 minutes. Let it finish.
2. The queue then empties by itself. If it is long, run more workers: `compose up -d --scale knowledge-base-worker=3`.
3. Files may have failed for good meanwhile: see [Knowledge files failed](#knowledge-files-failed).

These commands need both Compose files: `docker compose -f deploy/compose.yaml -f deploy/compose.knowledge-base.yaml ...`.

### Knowledge files failed

Files failed five times and are not tried again. Search misses them, or shows their old text. An outage of more than about 5 minutes does this to every file changed during it.

1. In the console, *Files* with status *failed* lists them. The worker's log says why (`message failed`).
2. Fix the cause. For one file, press *Check again*. For all, run `make check-knowledge` (in AWS, see [the guide](docs/aws-knowledge-base.md#when-files-failed)).
3. The alert ends when the failed-message queue is empty. `make check-knowledge` empties it; *Check again* does not.

### Knowledge queue unreadable

The knowledge base's api cannot ask SQS how long the queues are. Nobody would notice a stuck queue, so treat it as one.

1. The api's log has `queue lengths not read` with the error. `AccessDenied`: its role lacks `sqs:GetQueueAttributes` on one of the two queues. A connection error: SQS (locally `aws-emulator`) is unreachable.
2. Check `aws.queue_url` and `aws.failed_queue_url` in its config.

### Knowledge questions failing

Over 5% of the questions got a 5xx. A 429 from a team's limits does not count, and neither does "I can't find this".

1. The *Questions by status* panel tells them apart:
   - **503:** PostgreSQL, Qdrant or the gateway is down ([Dependency down](#dependency-down)), or no key snapshot has been loaded yet. The api's log names it (`dependency unavailable`).
   - **502:** the model did not answer in the form asked for, twice. Try another model alias.
   - **500:** a bug. The log has the error's type and where it was raised, never the question.
2. If the *model* line of *Where the time goes* has risen as well, look at the *gateway* dashboard.

### Agent runs stuck

Runs are open and no agent has taken a step for at least 5 minutes. Teams wait; nothing is lost. A ticket that waits for a person does not raise this.

1. Run `compose ps -a agent-runner-worker` and `compose logs --tail=100 agent-runner-worker`.
   - **It is down:** fix what the log says, then `compose up -d agent-runner-worker`.
   - **It is up and says nothing:** it hangs. `compose restart agent-runner-worker`; the runs go on where they were.
   - **`queue not reached`:** PostgreSQL is down ([Dependency down](#dependency-down)).
2. If runs only queue up while others are at work, run more workers: `compose up -d --scale agent-runner-worker=3`.

These commands need the agent runner's Compose file too: `docker compose -f deploy/compose.yaml -f deploy/compose.knowledge-base.yaml -f deploy/compose.agent-runner.yaml ...`.

### Agent runs broken

Runs ended because something broke. They are not tried again: once the cause is fixed, the team starts them anew. The alert names the result; in the console, *Agent runs* with status *failed* lists them.

- **`pickup_limit`:** llm-gateway, knowledge-base or the ticket system was down for about 5 minutes, or a worker crashed on the run each time. The worker's log has `run waits` with where it happened.
- **`ticket_refused`:** a person approved the ticket, but the ticket system would not take it. The usual cause is `TICKET_WEBHOOK_URL`: what listens there answers with a 4xx.
- **`internal_error`:** a bug. The log has `run broke` with the run's ID, the error's type and where it was raised, never the goal.

### Dependency down

PostgreSQL, Valkey, Kafka or Qdrant, or its exporter, is not answering.

| Down | Effect |
|---|---|
| PostgreSQL | admin API errors; team-manager and usage-ledger report not ready; gateways keep their last key snapshot; the ledger waits and lags |
| Valkey | rate limits let calls through; budgets degraded ([Budget store degraded](#budget-store-degraded)) |
| Kafka | usage events buffer, then drop; tenancy events wait in the outbox (keys reload every 30s instead); the ledger stops |
| Qdrant | the knowledge base answers questions with 503; files fail and are tried again ([Knowledge files failed](#knowledge-files-failed)) |

1. Run `compose ps` and `compose logs --tail=100 <postgres|valkey|kafka|qdrant>`. If only the exporter is down (`up{job="postgres"}` is 0 but the database answers), restart the exporter.
2. Run `compose up -d <dependency>`. The services reconnect by themselves. For PostgreSQL data loss, see [Backup and restore](#backup-and-restore).

## Testing

Each service tests itself in its own repo, with unit, integration and end-to-end tests and its own CI and coverage gate:

- llm-gateway also has the load and chaos test and its measured results.
- admin-console has browser tests (Playwright).

This repo tests the assembled system:

| Level | Command | Needs Docker |
|---|---|---|
| Compose file with every override | `make check-deploy` | no |
| The knowledge base's AWS template (cfn-lint) | `make check-aws` | yes |
| Prometheus config and recording rule tests (promtool) | `make check-observability` | yes |
| The shell scripts (daily and manual backup, restore, failover demo, database setup), with line coverage for SonarQube (bats under kcov; docker, psql and curl faked) | `make test-scripts` | yes |
| Acceptance (YAML, pytest + Tavern) through the edge, the edge's routing included | `make up-mock-llm` (or `make up`), then `make test-acceptance` | yes |
| The knowledge base through the edge: upload a file, ask, get its source, have it checked again | `make up-knowledge-base`, then `make test-acceptance-knowledge-base` | yes |
| Agents through the edge: a goal in, a ticket that names the uploaded file out, a goal with a salary refused, a ticket created once an approver approved it, and a run deleted by its team | `make up-agent-runner`, then `make test-acceptance-agent-runner` | yes |
| Accounts through the edge: a person signs up, is let in, may only look, becomes an admin, is removed; every service agrees | `make up-knowledge-base`, then `make test-acceptance-sign-in` | yes |
| Everything a PR needs without a stack | `make all` | yes |

CI runs all of them. Its e2e job builds the whole stack from each service's `main` with the mock provider and runs the acceptance tests through the edge.

## Project structure

```text
contracts/                    the Kafka events and internal HTTP APIs between the services (canonical copies)
deploy/compose.yaml           the local stack: the four core services, the edge, PostgreSQL, Kafka, Valkey, observability
deploy/compose.knowledge-base.yaml  the optional knowledge base, Qdrant, and an S3 and SQS emulator
deploy/compose.agent-runner.yaml  the optional agent runner
deploy/ticket-inbox/          stands in for a ticket system in the local stack
deploy/compose.*.yaml         its variants: mock-llm, local-llm (Ollama), tls
deploy/nginx/                 the edge's config and its routes (edge-routes.conf)
deploy/docker/                the edge's Dockerfile
deploy/postgres/              creates each service's database and role on first start; the daily backup
deploy/prometheus/            scrape config, recording rules and their tests
deploy/grafana/               dashboards, data sources and alerts
deploy/loki/, deploy/tempo/   log and trace storage
deploy/aws/                   the knowledge base's AWS template, and what sets up the local emulator
scripts/ops/                  backup and restore, per database
scripts/demo/                 the failover demo (make up-local-llm)
tests/acceptance/             YAML acceptance tests through the edge, and their per-environment configs
tests/scripts/                the shell scripts' unit tests (bats) and the image that runs them under kcov
docs/aws-knowledge-base.md    running the knowledge base on AWS's S3 and SQS
docs/adding-code.md           where a change goes: which repo, and the recipes inside a service
```

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `make up` fails with `unable to prepare context` | The service repos are not cloned beside this one. Run `make repos`, or set `SWITCHYARD_REPOS`. |
| The gateways exit at startup naming `GEMINI_API_KEY` | `.env` is missing or has no key. Create it with `GEMINI_API_KEY=<your key>`, or use `make up-mock-llm`. |
| team-manager or usage-ledger exits: `password authentication failed`, or `database ... does not exist` | The PostgreSQL volume predates the per-service databases. Drop it once: `docker compose -f deploy/compose.yaml down -v`, then `make up`. |
| PostgreSQL keeps restarting: `database files are incompatible with server` | The volume was made by an older PostgreSQL major version. Move the data by dump and restore, or drop the volume ([Backup and restore](#backup-and-restore)). |
| `/ready` stays 503 on the gateway | It has no key snapshot yet. Check that team-manager is up, and that both use the same `deploy/secrets/service_token`. |
| 401 `invalid_api_key` right after creating a key | The replicas reload keys within about a second; retry. If it persists, the key was revoked or has expired. |
| 429 `rate_limit_exceeded` | The team's `rps` and `burst` are too low for its traffic; raise them on the admin API or in the console. |
| 429 `budget_exceeded` | The team spent its monthly budget. Raise `budget_micros`, or wait for the next UTC month. |
| 429 `edge_rate_limited` | One client address went over the edge's rate limit, so the edge refused the calls before any service saw them. |
| 503 `budget_unavailable` | Valkey or usage-ledger is down and this replica does not know the team's month yet. Bring them back; known teams keep working meanwhile. |
| 502 with `attempts` listed | Every chain entry failed. Each attempt names its provider, model and the status it got: 429 for a quota, 5xx for an outage, 401 or 403 for a bad key. |
| 400 `upstream_rejected` | The provider refused the request itself, such as a prompt longer than the model takes. Sending it again will not help. |
| 502 `upstream_rejected` | The provider refused the gateway: a bad API key, or a model it does not offer. The message holds its status. |
| 502 `service_unreachable` or 504 `service_timeout` | The edge got no answer from the service behind the path. Check that it runs: `docker compose -f deploy/compose.yaml ps`. |
| Status 499 in logs and metrics | The client left before its answer was ready. Not an error of the service. |
| The console asks you to sign in again | Your 12-hour session ended, or you lost access. With the admin token: `deploy/secrets/admin_token` was regenerated, so use the current one. |
| The edge answers 404 or 502 after a config change | Its config is bind-mounted: recreate it (`docker compose -f deploy/compose.yaml up -d --force-recreate edge`). |
| `make up-local-llm` answers from Gemini only | The model is still downloading, or Ollama is out of memory (2 GB). `docker compose -f deploy/compose.yaml -f deploy/compose.local-llm.yaml logs ollama`. |
| `curl https://localhost:8443` fails the certificate check | The certificate is self-signed: install mkcert and delete `deploy/certs/`, or pass `--cacert deploy/certs/edge.pem`. |

## Design decisions

- **Services own their data.** team-manager's database holds teams and keys; usage-ledger's holds the ledger. A service learns another's data only through a contract: an internal API, or an event on Kafka. A schema change in one service never breaks another.
- **The gateway keeps working when the services it calls don't.** It serves from its last key snapshot while team-manager is down. While usage-ledger is down, it charges budgets against the counters already in Valkey. Calls stop only for what it cannot know.
- **Budgets are reserved before the call, settled after.** A call reserves its worst-case cost (its `max_tokens` at the dearest price in the chain) and settles at its real cost. Concurrent calls can never overspend a budget, only briefly under-use it.
- **Degraded, not down, when Valkey fails.** For teams it has seen this month, each replica keeps spending from its share of what was left (`1/gateway_replicas`). It refuses teams it has not seen. A bounded overspend is better than an outage; an unbounded one is not.
- **An outbox, not dual writes.** team-manager writes each change and its event in one transaction and relays the event to Kafka. A key revocation can never be saved without its event, or the other way round.
- **Events in, ledger by event ID.** Usage events are written to the ledger once each, by event ID, so a redelivery or a replayed partition never charges twice.
- **No fallback once a stream has started.** A provider that fails mid-stream ends the client's stream with an error event and `[DONE]`. Splicing a second provider's answer onto the first would hand the client text that no model wrote.
- **Providers by config.** Each provider type is an adapter behind one port, chosen by a factory from `type:` in the config. A new OpenAI-compatible endpoint needs no code.
- **The gateway never stores or logs prompts and completions.** Only token counts, costs and IDs leave the request. The knowledge base does store the text of the files given to it, after removing pay and personal data, and the agent runner keeps goals and drafted tickets for 90 days; no detector is perfect, so never connect payroll or HR folders to the knowledge base's bucket.

## Roadmap

- **TPM limits:** tokens per minute beside requests per second.
- **Semantic cache:** answer repeated prompts from a cache, per team and opt-in.
- **Helm chart:** the stack on Kubernetes, with the same probes and secrets.
- **More providers:** native adapters beyond the OpenAI-compatible one (Bedrock, Vertex).

## Security

Prompt and completion text is never logged, and the gateway never stores it. What the two optional services store, and how to report a vulnerability, is in [SECURITY.md](SECURITY.md).

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md). Every change goes through a pull request with all CI checks passing.

## License

[Apache License 2.0](LICENSE)
