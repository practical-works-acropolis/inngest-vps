# inngest-vps

**One-command self-hosted [Inngest](https://www.inngest.com/) on AWS Lightsail or Fly.io.**

The original Lightsail/Terraform path remains the default. The additive Fly target runs Inngest OSS on Fly, uses Fly's TLS termination and a Fly Redis service, and connects to Supabase Postgres. Neither target uses Inngest Cloud.

Inngest Cloud is great, but the Hobby tier caps concurrency and crons. Self-hosting gives you full control for about **$12/month** on a 2 GB Lightsail box. Inngest ships Docker images and docs, but there is no single "deploy button" for a production-ready stack with TLS, Postgres, and Redis. This repo is that button.

## Automated tests

The deployment guards have a credential-free shell test. Run it from the repository root:

```bash
./scripts/deploy-config.test.sh
./scripts/compose-images.test.sh
./scripts/remote-bootstrap.test.sh
```

It exercises both sync modes with command stubs, verifies that Fly mode does not invoke SSH or rsync, verifies that an ambient `FLY_APP_NAME` does not redirect the default Lightsail mode, and verifies that an invalid Supabase schema or missing `sslmode=require` fails before `flyctl` is called.

`compose-images.test.sh` fails on any floating image tag in `docker-compose.yml` (HOMEINFRA-913). Caddy, Postgres and Redis are pinned by digest, so `docker compose pull` on a deploy never fetches a new build. Bump a digest on purpose, in its own PR: changing an image reference recreates that container, and recreating Postgres or Redis interrupts every app for about two minutes.

`remote-bootstrap.test.sh` stubs docker and curl and walks the deploy cases below (HOMEINFRA-933): no change, Caddyfile only, a postgres/redis recreate with and without `INSTALL_ALLOW_DB_RESTART=1`, an invalid Caddyfile, an unreadable dry-run plan, and `/health` other than 200. It also runs `install.sh` end to end with ssh and rsync mapped onto a temp dir, proving a refused deploy leaves the live tree and its env file byte-for-byte unchanged.

## How this compares to Inngest's deployment options

[Inngest's deployment docs](https://www.inngest.com/docs/platform/deployment) list six paths. They solve different problems:

| Official option | What it optimizes for | Where the work lands on you |
|-----------------|----------------------|-----------------------------|
| **Vercel / Render / DigitalOcean / Cloudflare Pages** | Inngest **Cloud** calling your functions on that platform | Platform deploy + Inngest Cloud account. Hobby concurrency/cron limits still apply. Great when you live on one host and want managed sync. |
| **Deploy on any platform** | Flexibility: run the SDK anywhere | You choose Cloud vs self-host, env vars, TLS, and how apps register. Docs, not a stack. |
| **[Self-host Inngest](https://www.inngest.com/docs/self-hosting)** | Run the orchestrator yourself | Docker image + flags/config. You still provision the VM, Postgres, Redis, HTTPS, DNS, and worker registration (OSS has no Cloud sync API). |

**inngest-vps** is opinionated glue for that last gap: not a new runtime, just the boring production stack Inngest documents but does not ship as one unit.

| | Inngest Cloud + platform integration | Official self-host docs | **inngest-vps** |
|---|:---:|:---:|:---:|
| Orchestrator | Inngest Cloud | Self-hosted OSS | Self-hosted OSS |
| Typical cost | Free tier → paid | VM + DB (you size it) | **~$12/mo** Lightsail default |
| Postgres + Redis | Managed by Inngest | You wire it up | **Included** in Compose |
| HTTPS / public URL | Your app host handles it | You wire it up | **Caddy + Let's Encrypt** |
| VM + firewall + static IP | Your platform | You wire it up | **Terraform** (Lightsail) |
| Worker app sync | Integrations / Cloud API | Manual dashboard or `urls:` in config | **`sync-apps.sh`** (generates `inngest.yaml`, reloads server) |
| Deploy entrypoint | Platform-specific | `docker run` / compose yourself | **`aws login` → `./scripts/up.sh`** |

**Pick Inngest Cloud integrations** if you're on Vercel (or similar), happy on Hobby/Pro, and want zero ops on the orchestrator.

**Pick official self-host** if you want full control and already have Kubernetes, RDS, and an ingress story.

**Pick inngest-vps** if you outgrew Hobby limits, want self-host on a single cheap VPS, and would rather run one script than assemble Postgres, Redis, Caddy, Terraform, and OSS worker polling from scratch.

Your app workers can stay on Coolify, Railway, Vercel, or anywhere public HTTPS. Only the **Inngest server** runs on Lightsail; point them at it with `INNGEST_BASE_URL` + the keys from `./scripts/install.sh --print-env`.

## Fly.io target (additive)

The Fly path is a sibling to `./scripts/up.sh`; it does not replace Lightsail or Terraform:

```bash
cp fly.toml.example fly.toml
cp .env.example .env
# Set keys and the values below in .env (or export them)
export FLY_APP_NAME=inngest-oss
export FLY_REDIS_URL=redis://<redis-app>.internal:6379
export INNGEST_POSTGRES_URI='postgresql://postgres.<project-ref>:<password>@aws-0-<region>.pooler.supabase.com:5432/inngest?sslmode=require&options=-c%20search_path%3Dinngest'
./scripts/up-fly.sh
```

Create the `inngest` database (or use another dedicated database) in Supabase. The session pooler URI must use port `5432`, include `sslmode=require`, and use a dedicated/non-tenant schema. The example uses `search_path=inngest`; do **not** use the tenant RLS schema `app`, and do not put Inngest system tables in it. URL-encode query parameters as shown. `INNGEST_POSTGRES_URI` is passed to Inngest unchanged.

Fly terminates TLS at the edge, so `https://<FLY_APP_NAME>.fly.dev/health` is the health check. `fly.toml` disables auto-stop and keeps at least one machine running. Redis is expected to be a separate Fly app reachable on its private `.internal` address. Set `FLY_REDIS_URL` to its private URL; the deployment stores it as `INNGEST_REDIS_URI`.

`./scripts/install.sh --print-env` remains the worker contract for either target and does not require `INNGEST_LIGHTSAIL_IP`. It prints `INNGEST_BASE_URL`, `INNGEST_EVENT_KEY`, `INNGEST_SIGNING_KEY`, and `INNGEST_DEV=0`. Worker serve paths vary by framework: use `/api/inngest` for the OpsATC pilot and many Next.js/Express workers, or `/inngest` for Mastra. Put the actual public endpoint in `sync-apps.conf`.

Fly sync is deliberately OSS poll-based: `./scripts/sync-apps.sh --write-yaml` regenerates `inngest.yaml` from `sync-apps.conf`; `./scripts/sync-apps.sh --fly` deploys it. `./scripts/sync-apps.sh --check` only probes worker URLs. The default sync target is Lightsail, so a `FLY_APP_NAME` in `.env` or the shell cannot change an existing Lightsail command; choose Fly explicitly with `--fly` (or `INNGEST_TARGET=fly`). There is no Lightsail SSH on the Fly path and no Inngest Cloud REST sync (OSS returns 501).

Clean-clone verification:

```bash
git clone https://github.com/practical-works-acropolis/inngest-vps.git && cd inngest-vps
cp fly.toml.example fly.toml
# configure .env, Supabase, Fly Redis, and sync-apps.conf
./scripts/install.sh --print-env
./scripts/up-fly.sh
curl -fsS "https://${FLY_APP_NAME}.fly.dev/health"
FLY_APP_NAME="$FLY_APP_NAME" ./scripts/sync-apps.sh --check
FLY_APP_NAME="$FLY_APP_NAME" ./scripts/sync-apps.sh --write-yaml
FLY_APP_NAME="$FLY_APP_NAME" ./scripts/sync-apps.sh
```


| Piece | Role |
|-------|------|
| **Inngest OSS** | Event API, executor, dashboard UI |
| **Postgres 17** | Persistent state (not SQLite) |
| **Redis 7** | Queue + run state |
| **Caddy** | Automatic HTTPS (Let's Encrypt) |
| **Terraform** | Lightsail instance, static IP, firewall |

Stack runs in Docker Compose on Ubuntu 24.04. Scripts handle AWS auth, provisioning, deploy, and worker registration.

## Prerequisites

- macOS or Linux with Homebrew (or install tools manually)
- AWS account
- AWS CLI 2.32+ (`aws login` supported)
- Terraform, rsync, OpenSSH
- A domain (e.g. `inngest.example.com`) you can point at the VPS

```bash
./scripts/prereqs.sh   # optional: install aws, terraform, rsync
```

## Quick start

```bash
git clone <this-repo> inngest-vps && cd inngest-vps
chmod +x scripts/*.sh scripts/lib/*.sh

./scripts/init.sh          # .env + sync-apps.conf from examples
# Edit .env → INNGEST_DOMAIN=inngest.example.com
# Edit sync-apps.conf → your worker apps (can be empty at first)

aws login                  # browser sign-in, no access keys required
./scripts/up.sh            # Lightsail + stack + deploy (~5 min)
```

After provision completes:

1. **DNS** — A record `INNGEST_DOMAIN` → static IP from output (grey-cloud / DNS-only for easiest TLS)
2. **Workers** — `./scripts/install.sh --print-env` → paste into each app's env, set `INNGEST_DEV=0`, redeploy
3. **Sync** — `./scripts/sync-apps.sh` → registers workers with the Inngest server
4. **Verify** — `curl -fsS https://<your-domain>/health` and open the dashboard → Apps

## Commands

| Command | Purpose |
|---------|---------|
| `./scripts/init.sh` | First-time local config from examples |
| `./scripts/up.sh` | Full deploy (Terraform + install) |
| `./scripts/provision.sh --install` | Re-sync stack to existing VPS |
| `./scripts/provision.sh --destroy` | Tear down AWS resources |
| `./scripts/install.sh --print-env` | Worker env vars to copy |
| `./scripts/sync-apps.sh` | Probe workers + reload Inngest poll config |
| `./scripts/sync-apps.sh --check` | Probe worker URLs only |
| `./scripts/test-caddy-gate.sh` | Prove the Caddy auth gate (docker; no VPS) |

## Connect your apps

Self-hosted Inngest requires each worker to use the **same** event key and signing key as the server, plus:

```bash
INNGEST_DEV=0
INNGEST_BASE_URL=https://<INNGEST_DOMAIN>
INNGEST_EVENT_KEY=<from print-env>
INNGEST_SIGNING_KEY=<from print-env>
```

### Signed mode, not dev mode (HOMEINFRA-294)

`INNGEST_DEV=1` is not a fix for a worker that "gets 401s". In dev mode the SDK skips signature checks, so a SERVE app's public route (`/inngest`, `/api/inngest`) accepts unsigned registration `PUT`s and, very likely, unsigned invocations from anyone. The server's own surfaces stay gated (see Ops). This hole is on the app side.

- **Prefer Connect.** A Connect worker dials out to `/v0/connect` and has no inbound invoke route. Run it with `INNGEST_DEV=0` and the server's `INNGEST_SIGNING_KEY`. newsroom (formerly niche-fleet) runs this way against this server (newsroom#250). The Connect gateway refuses a worker without the signing key in either mode.
- **A SERVE app stays on `INNGEST_DEV=1` only until it moves.** Move it to Connect, or to `INNGEST_DEV=0` once an unsigned `PUT` to its route is shown to return 401 while the server's own sync still succeeds.
- **Cut over one app at a time:** write the app's pause flags, set `INNGEST_DEV=0` with `INNGEST_SIGNING_KEY` and `INNGEST_EVENT_KEY`, and redeploy (Connect apps get a redeploy, never a `PUT`). Then check that the Apps page shows the same function count as before and that runs succeed, before you lift the pause.
- **Rotation:** `scripts/rotate-inngest-keys.sh` changes the key on the server and on every worker it lists. A worker it misses is refused by the gateway, and in signed mode also rejects every invocation, so keep `WORKERS` complete.

Add entries to `sync-apps.conf`:

```
my-app-id|https://my-app.example.com/api/inngest
```

**Mastra note:** `@mastra/server` serves Inngest at `/inngest`, not `/api/inngest`. Use the path your app actually exposes.

**OSS sync note:** Inngest Cloud has a REST "sync app" API. Self-hosted OSS does not (`501 not implemented`). This repo syncs by listing worker URLs in `inngest.yaml`; the Inngest server polls them. `./scripts/sync-apps.sh` regenerates that file and reloads the container. You can also use **Apps → Sync manually** in the dashboard.

## AWS auth

Solo operator flow — no IAM bootstrap, no console:

```bash
aws login
./scripts/up.sh
```

Terraform credentials come from `aws configure export-credentials` (works with `aws login`; plain Terraform does not read the login cache).

Classic alternative: `aws configure` with access keys.

## Cost and sizing

| Resource | Default | Price |
|----------|---------|-------|
| Lightsail `small_2_0` | 2 GB RAM, 1 vCPU | **~$12/mo** |
| Static IP | attached | included |

Memory limits in `docker-compose.yml` (~1.75 GB for containers). Default `INNGEST_QUEUE_WORKERS=200`.

## TLS options

**A) Grey-cloud DNS (default)** — Caddy obtains Let's Encrypt certs automatically. Set `INNGEST_DOMAIN` in `.env`.

**B) Orange-cloud + origin cert** — See comments in `caddy/Caddyfile`; mount Cloudflare origin certs under `./certs/`.

## Terraform

`terraform/aws/` — Lightsail instance, static IP, SSH key, firewall (22 from your IP, 80/443 public). Applied automatically by `provision.sh`. State stays local (gitignored).

Copy `terraform/aws/terraform.tfvars.example` or let the script generate `terraform.tfvars` on first run.

## Ops

```bash
ssh ubuntu@$(terraform -chdir=terraform/aws output -raw static_ip) \
  'cd /opt/inngest && sudo docker compose logs -f inngest'
```

Inngest's MCP endpoint (`/mcp`, v1.40+) issues sessions without checking credentials, and its tools can invoke and cancel functions. Caddy only passes `/mcp` requests carrying `Authorization: Bearer $INNGEST_MCP_BEARER` (set in `.env`, never committed); anything else gets `401`, and an unset value closes `/mcp` entirely. Clients such as the factory's `.mcp.json` send the same value as `INNGEST_API_KEY`. Rotate by changing both and recreating `caddy`.

### Proxy gate: dashboard and GraphQL API (HOMEINFRA-195)

Inngest serves its dashboard and its GraphQL API (`/v0/gql`) with no authentication, and the schema includes `invokeFunction`, `rerun`, `cancelRun` and `createApp`/`updateApp`/`deleteApp`. The server also answers `POST /invoke/{slug}` without checking keys, and exposes `/debug` (pprof) and `/metrics`. Caddy therefore splits every request three ways:

| Paths | Who passes |
|---|---|
| `/e/*`, `/fn/*`, `/v0/connect`, `/v0/connect/*`, `/v0/runs/*`, `/v0/telemetry`, `/v1/*`, `/api/v2/*`, `/v2/*`, `/health`, `/dev`, `/dev/*` | Anyone. The server authenticates these itself. |
| `/mcp`, `/mcp/*` | `Authorization: Bearer $INNGEST_MCP_BEARER` only (see above) |
| `GET /status.json` | Same as `/metrics`: the metrics bearer, the operator bearer or basic auth. The nightly status file (below), served from disk, never proxied |
| `GET /metrics` (exact path) | Also `Authorization: Bearer $INNGEST_METRICS_BEARER`, a scrape-only credential (below). The operator bearer and basic auth still work. |
| Everything else: `/`, every dashboard route and asset, `/v0`, `/v0/gql`, `/invoke/*`, `/debug/*`, `/metrics` | `Authorization: Bearer $INNGEST_SIGNING_KEY` (machines) **or** basic auth `INNGEST_DASHBOARD_USER` / `INNGEST_DASHBOARD_HASH` (humans) |

Caddy strips the credential before proxying the operator paths, so it never reaches the inngest logs. If a value is unset, its gate is **closed**, not open.

**Metrics scrape credential (HOMEINFRA-575).** The status box's VictoriaMetrics (practical-works-acropolis/monitoring-plane, `inngest` scrape job) reads `inngest_queue_depth` from `/metrics`. It sends `INNGEST_METRICS_BEARER`, never the signing key, because the signing key can invoke functions. That bearer opens `GET /metrics` and nothing else: not `/v0/gql`, `/invoke`, `/debug`, `/mcp` or the dashboard. The value lives in Infisical as `INNGEST_METRICS_BEARER` (home-edge / prod / `/ci/`), where monitoring-plane's deploy reads it, and in this VPS's `.env` under the same name. To set or rotate it:

```bash
openssl rand -hex 32            # store as INNGEST_METRICS_BEARER in Infisical
# in .env on the VPS:  INNGEST_METRICS_BEARER=<same value>
sudo docker compose up -d --force-recreate caddy
# then redeploy the evidence plane so its scrape file carries the new value
```

**Why the SDK list is complete.** It comes from the inngest/inngest **v1.46.0** router (`pkg/devserver/devserver.go` mounts, `pkg/api/api.go`, `pkg/devserver/api.go`, `pkg/coreapi/coreapi.go`, `pkg/api/apiv1/apiv1.go`, `pkg/connect/service.go`):

- `/e/{key}`: event ingest. Checked against the event key.
- `/fn/register`: app sync, signing key. `/fn/remove` and `/fn/*-limit` sit in the same signing-key group.
- `/v0/connect/start` and `/v0/connect/flush` (signing key) on 8288. The Connect WebSocket at `/v0/connect` goes to the gateway on 8289, which checks a JWT minted by `start`.
- `/v0/runs/{id}/batch|actions`: the SDK's large-payload fetch. `DELETE /v0/runs/{id}` and `/v0/telemetry` are signing-key routes too.
- `/v1/*`: checkpoint (`/v1/checkpoint`, `/v1/http/runs`), signals, events, runs, cancellations, traces and realtime. All use signing-key middleware, except checkpoint `output` and realtime, which use run-scoped JWTs.
- `/api/v2/*` and the alias `/v2/*`: signing key. `/api/v2/operations` is a read-only catalog.
- `/health`: anonymous liveness. `/dev`: signing key. `/dev/traces` is an anonymous OTLP intake that was already public and is left as it was.

A route missing from the list fails closed: the SDK would get a basic-auth `401`, never an open door. If an Inngest upgrade adds an SDK route, add it to `@sdk` in `caddy/Caddyfile` and to `scripts/test-caddy-gate.sh`.

**Logging into the dashboard.** Open `https://$INNGEST_DOMAIN/`. The browser asks for a username and password once and reuses them for the SPA's `/v0/gql` calls. To set or change the login:

```bash
docker run --rm -it caddy:2-alpine caddy hash-password   # prompts; prints a bcrypt hash
# in .env on the VPS (single quotes, or compose interpolates the $):
#   INNGEST_DASHBOARD_USER=<name>
#   INNGEST_DASHBOARD_HASH='<hash>'
sudo docker compose up -d --force-recreate caddy
```

**Dashboard behind Cloudflare Access (HOMEINFRA-233).** For a remembered Google sign-in instead of a basic-auth prompt, the dashboard is also served at `inngest-ui.<zone>`, and basic auth on `$INNGEST_DOMAIN` stays as the break-glass path:

```
browser -> Cloudflare Access (Google, 1-month session) -> tunnel -> cloudflared -> caddy:8081 -> inngest:8288
workers -> inngest.<zone> (grey cloud, unchanged) -> caddy:443 -> inngest:8288 / 8289
```

- `$INNGEST_DOMAIN` is **never** orange-clouded. Cloudflare's proxy imposes a ~100s response limit and idles WebSockets, which kills long steps and Connect (HOMEINFRA-219). Only the new hostname goes through Cloudflare, and no worker uses it.
- `cloudflared` is a remote-managed tunnel (token `CLOUDFLARE_TUNNEL_TOKEN` in `.env`, profile `dashboard-access`). Its one public hostname points at `http://caddy:8081` with **Protect with Access** on, so cloudflared rejects any request without a valid Access JWT for that application. Port 8081 is never published, so there is no origin to reach around Access.
- Caddy's `:8081` listener serves the dashboard and the same-origin APIs it calls (`/v0/gql`, `/v0`, `/api/v2/operations`, `/v0/telemetry`, `/dev`, `/invoke/*`). The SPA calls `/v0/gql` relative to its own origin (checked in the v1.46.0 bundle), so it works on either hostname. Worker routes, `/mcp`, `/debug/*` and `/metrics` answer 404 there. A request with no `Cf-Access-Jwt-Assertion` gets 403: a tripwire for a hostname published without its Access application, not the boundary.
- Caddy strips the Access JWT, the `CF_Authorization` cookie and any `Authorization` header before proxying, and deletes them from its log.

Start or restart the tunnel: `sudo docker compose --profile dashboard-access up -d --no-deps cloudflared`. `install.sh` and `remote-bootstrap.sh` run `up -d` without the profile, which neither starts nor stops it. `CLOUDFLARE_TUNNEL_TOKEN` must also be in the deploying checkout's local `.env`, or the env guard refuses the next `install.sh`. Tested by `scripts/test-caddy-gate.sh` (`ui_matrix`, and a compose check that 8081 stays unpublished).

**Machine callers** send `Authorization: Bearer <INNGEST_SIGNING_KEY>` to `/v0/gql`. `scripts/rotate-inngest-keys.sh` reads the key from `.env` and recreates **both** `inngest` and `caddy` on rotation, so the gate always follows the current key. Any caller outside the script's `WORKERS` list must get the new key too.

**Deploy order.** Every `/v0/gql` caller must send the bearer **before** this gate deploys, or it starts getting `401`:

1. factory `apps/mcp` `inngest-runs.ts` and `packages/ops` verify-sweep
2. newsroom `inngest-registration.ts`
3. then this repo: add `INNGEST_DASHBOARD_USER` and `INNGEST_DASHBOARD_HASH` to the **local** `.env` of the checkout that deploys the box (`INNGEST_SIGNING_KEY` is already there), run `./scripts/install.sh <ip>`, and recreate `caddy`.

`install.sh` copies the local `.env` over the VPS's, so an edit made only on the VPS is lost on the next deploy. Before it copies anything it compares the two files by hash and prints names only (HOMEINFRA-229). Names the local file adds go through. A name the copy would delete or change stops the deploy, and so does a missing local `.env` when the VPS already has one, because `ensure_env` would mint new keys. `INSTALL_ENV_OVERWRITE=1` is the deliberate override. Tested by `./scripts/install-env-guard.test.sh` (stubbed ssh, no host needed).

**What a deploy restarts (HOMEINFRA-933).** `install.sh` pushes the tree and `.env` to a staging dir on the box, `/opt/inngest/.deploy-state/next` (seeded from the live tree; the excludes are listed once, in `scripts/deploy-excludes.txt`), and runs the staged `remote-bootstrap.sh`. Every check below runs against the staged files, and nothing under `/opt/inngest`, `.env` included, changes until they all pass; then the staged tree is published over the live one. The bootstrap touches only what changed. It runs `docker compose up -d --dry-run` on the staged compose file and `.env`, resolved against `/opt/inngest` so bind mounts compare like for like, and prints the plan (`Plan: recreate [...], create [...]`). A plan that recreates `postgres` or `redis` stops the deploy before anything changes, because that drops every app's Inngest connection for about two minutes; rerun with `INSTALL_ALLOW_DB_RESTART=1 ./scripts/install.sh <ip>` when the restart is deliberate. Such a deploy then restarts `inngest` once, after the recreated databases are healthy, so it does not keep dead pooled connections and crash minutes later (HOMEINFRA-934); the summary says `Restarted: inngest (after db recreate).` Any compose edit to those services, or a new image digest, recreates them. `caddy/Caddyfile` is validated in a one-off caddy container (`docker compose run --rm --no-deps caddy caddy validate`) before anything is published, so an invalid file fails the deploy and the old config keeps serving. A Caddyfile change on a caddy that is not being recreated goes live with `caddy reload` inside the running container. The last file caddy loaded is kept in `.deploy-state/Caddyfile.applied` on the box. The deploy ends with `Recreated: ... Created: ... Reloaded: ...` and requires `https://<domain>/health` through Caddy to answer 200 (only a warning on a fresh provision, where caddy is created and may still be waiting on DNS or its certificate).

**Access-log audit for anonymous GraphQL writes.** After each deployment, record the deployment time or commit and inspect the Caddy JSON access log from that time through now. This is a read-only audit; do not copy `.env`, headers, request bodies, or response bodies into the record. The log filter removes `Authorization` before output. From the VPS, use the service's configured Docker log retention window:

```bash
SINCE='2026-10-08T00:00:00Z'  # replace with the deployment start; do not include credentials
sudo docker logs --since "$SINCE" caddy 2>/dev/null \
  | jq -r '
      (.request.uri // "") as $uri
      | ($uri | split("?")[0]) as $path
      | select($path == "/v0/gql" and (.request.method == "POST" or .request.method == "GET"))
      | [(.ts // "-"), .request.method,
         (if .request.method == "POST" then "POST-body-not-retained"
          elif ($uri | contains("?query=")) then "GET-query-present"
          else "GET-no-query" end),
         $uri, (.status // 0), (.request.remote_ip // "-")] | @tsv' \
  > /tmp/inngest-anonymous-gql-access.tsv
```

The third TSV column is the operation indicator. `POST-body-not-retained` means the request was a write-capable GraphQL POST, but Caddy does not retain its body, so this log cannot identify the named GraphQL operation. `GET-query-present` means a query string was supplied; `GET-no-query` is the bare endpoint. The method/path indicator is the honest limit of this audit: do not claim that a named mutation was or was not observed from these logs alone. A `2xx` response to any anonymous-looking POST is the finding to investigate, regardless of the operation name. Review the TSV for `401`/`403` responses and any `2xx`/`4xx` response that reached the upstream. The proxy strips credentials, so `/v0/gql` `2xx` responses are evidence that an accepted operator or dashboard credential was supplied, while `401`/`403` responses are anonymous or invalid-credential attempts. Never infer identity from an IP address. Record the command, time range, line count, status/method/operation-indicator summary, and the limitation that exact GraphQL operation names are unavailable. If the retained logs do not reach back to the deployment, record that limitation and the earliest available timestamp instead of claiming a clean history.

**Machine-readable audit summary (no secrets):** The audit artifact is TSV, so summarize it with `awk`, not `jq`:

```bash
awk -F '\t' 'NF { counts[$2 "\t" $3 "\t" $5]++ }
  END { for (key in counts) print counts[key], key }' \
  /tmp/inngest-anonymous-gql-access.tsv | sort -k2,2 -k3,3 -k4,4n
```

The audit artifact contains timestamps, method, operation indicator, path, status, and remote IP only. Delete it after the card records the counts and finding.

**Test the gate** locally or in CI (needs docker and curl): `./scripts/test-caddy-gate.sh`. It runs `caddy validate`, then a curl matrix against the real `caddy/Caddyfile` with a stub upstream, with credentials set and with them unset. The matrix includes anonymous bare and URL-encoded query-form GETs plus JSON POSTs to `/v0/gql`, and proves authenticated machine access still reaches the upstream without forwarding the credential. It also sends a real WebSocket upgrade to `/v0/connect` and checks that it reaches the gateway port with its `Upgrade` header.

Nightly job on the VPS, installed by `remote-bootstrap.sh` on every deploy: `scripts/nightly-maintenance.sh` at 03:00 runs the two steps below one after the other, never side by side, and skips a night if the previous one is still running. Log: `/var/log/inngest-nightly.log`. Tests: `./scripts/nightly.test.sh`, and `./scripts/cron.test.sh` for the crontab install (`scripts/lib/cron.sh`).

At the end of every night it writes `status/nightly.json`, which Caddy serves at `GET /status.json`, gated like `/metrics`, for the cockpit's Systems screen (FACT-2353). No secrets, numbers and timestamps only:

```json
{"schema":1,"written_at":"2026-12-10T05:12:44Z","disk":{"mount":"/","used_pct":61},"nightly":{"started_at":"2026-12-10T03:00:01Z","finished_at":"2026-12-10T05:12:44Z","exit":0},"dumps":{"count":2,"newest":"inngest-20261210-041502.sql.gz","newest_bytes":2251799813}}
```

A skipped night (previous run still holding the lock) leaves the last file alone, so its age is the alarm. Until the first night after a deploy, `/status.json` answers 404.

1. `scripts/pg-retention.sh`: deletes run history for runs that **finished** more than 7 days ago, following Inngest's self-hosting runbook (`docs/POSTGRES_RETENTION.md` in inngest/inngest). Self-hosted Inngest never truncates history on its own, and the runs list slows as it grows. In-flight runs are never touched. Log: `/var/log/inngest-pg-retention.log`.
2. `scripts/backup-pg.sh`: Postgres dump. The dumps share the database's disk, so it keeps **2** (tonight's and last night's), prunes before it dumps, refuses to dump when free space is short, and writes to a partial file first so a failed dump never replaces a good one. Log: `/var/log/inngest-pg-backup.log`.

The dumps are still on the box, so they do not survive losing the disk. The off-box copy to house MinIO is HOMEINFRA-917.

## Project layout

```
inngest-vps/
├── docker-compose.yml      # Lightsail Inngest + Postgres + Redis + Caddy
├── fly.toml.example       # Fly app config (copy to fly.toml)
├── Dockerfile             # Fly Inngest image with poll config
├── caddy/Caddyfile         # mounted as a directory, so a deploy can reload it in place
├── inngest.yaml.example    # generated → inngest.yaml (gitignored)
├── sync-apps.conf.example  # copy → sync-apps.conf (gitignored)
├── scripts/
│   ├── up.sh               # entry point
│   ├── provision.sh        # Terraform + install
│   ├── install.sh          # rsync stack to VPS
│   ├── sync-apps.sh        # worker registration (OSS poll)
│   ├── test-caddy-gate.sh  # Caddyfile auth-gate test matrix
│   └── lib/                # aws + shared helpers
└── terraform/aws/        # Lightsail
```

## License

MIT — see [LICENSE](./LICENSE).

Inngest is a trademark of Inngest, Inc. This project is not affiliated with or endorsed by Inngest.
