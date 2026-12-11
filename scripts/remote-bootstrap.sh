#!/usr/bin/env bash
# Runs ON the Lightsail VPS, from the STAGED tree: install.sh pushes the tree and .env to
# /opt/inngest/.deploy-state/next and runs this script from there.
#
# A deploy touches only what changed (HOMEINFRA-933):
#   1. `up -d --dry-run` on the staged files names every container the deploy would recreate.
#   2. A recreate of postgres or redis stops the deploy unless INSTALL_ALLOW_DB_RESTART=1:
#      it drops every CONNECT session and in-flight step for about two minutes.
#   3. The staged caddy/Caddyfile is validated in a one-off caddy container (same image, mounts
#      and env the deploy will use). Invalid: the deploy fails, old config serves.
#   Until 1-3 pass, nothing under /opt/inngest changes, .env included. Then the staged tree is
#   published over it and:
#   4. A Caddyfile change on a caddy that is not being recreated goes live by `caddy reload`.
#      A recreated postgres or redis is followed by one inngest restart once they are healthy.
#   5. /health through Caddy must answer 200 (a warning only when caddy was just created).
set -euo pipefail

LIVE="${INNGEST_DIR:-/opt/inngest}"
STAGE="${LIVE}/.deploy-state/next"
cd "$LIVE"

if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi

mkdir -p backups scripts status .deploy-state

dk() {
  if docker info >/dev/null 2>&1; then
    docker "$@"
  else
    sudo docker "$@"
  fi
}
dc() { dk compose "$@"; }
wait_healthy() { # wait_healthy <service>: until its container's healthcheck says healthy
  local try id status=unknown
  for (( try = 1; try <= ${DEPLOY_HEALTHY_TRIES:-150}; try++ )); do
    id="$(dc ps -q "$1")"
    if [[ -n "$id" ]]; then status="$(dk inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null || true)"; fi
    if [[ "$status" == healthy ]]; then return 0; fi
    sleep 2
  done
  echo "$1 is not healthy (last status: ${status}); stopping the deploy here." >&2
  return 1
}
# The staged compose file and .env, resolved against the LIVE directory: bind-mount sources then
# match the running containers', so the plan shows only real changes (a staging path would
# make every bind-mounted service look changed).
staged() { dc -f "${STAGE}/docker-compose.yml" --env-file "${STAGE}/.env" --project-directory "$LIVE" "$@"; }

for f in docker-compose.yml .env caddy/Caddyfile scripts/deploy-excludes.txt; do
  [[ -f "${STAGE}/${f}" ]] || { echo "No staged ${f} under ${STAGE}; deploy with scripts/install.sh. Nothing was changed." >&2; exit 1; }
done

CADDYFILE=caddy/Caddyfile
# The Caddyfile the running caddy last loaded. Every rsync --delete excludes .deploy-state/.
APPLIED=.deploy-state/Caddyfile.applied
CADDY_ARGS=(--config /etc/caddy/Caddyfile --adapter caddyfile)

staged pull

# Compose prints `DRY-RUN MODE -  Container <project>-<service>-<n>  <Running|Recreate|Create|...>`
# on stderr. Each container maps back to its service by the `-<service>-<n>` suffix.
if ! plan="$(staged up -d --dry-run 2>&1)"; then
  printf '%s\n' "$plan" >&2
  echo "docker compose up -d --dry-run failed; nothing was changed." >&2
  exit 1
fi
services="$(staged config --services)"
plan_states() { # plan_states <state>: the services the plan puts in that state, space-separated
  local name svc out=()
  while read -r name; do
    while read -r svc; do
      if [[ -n "$svc" && "$name" =~ -${svc}-[0-9]+$ ]]; then out+=("$svc"); break; fi
    done <<<"$services"
  done < <(awk -v want="$1" '{ for (i = 1; i < NF - 1; i++) if ($i == "Container") { if ($(i + 2) == want) print $(i + 1); break } }' <<<"$plan")
  if (( ${#out[@]} > 0 )); then printf '%s\n' "${out[@]}" | sort -u | xargs; fi
}
if ! grep -q ' Container ' <<<"$plan"; then
  # An unreadable plan looks exactly like "nothing to recreate", so it is never taken as one.
  printf '%s\n' "$plan" >&2
  echo "Could not read a container plan from docker compose up -d --dry-run; refusing to deploy blind." >&2
  exit 1
fi
recreate="$(plan_states Recreate)"
create="$(plan_states Create)"
echo "Plan: recreate [${recreate:-none}], create [${create:-none}]"

db_hits=()
for svc in postgres redis; do
  if [[ " ${recreate} " == *" ${svc} "* ]]; then db_hits+=("$svc"); fi
done
if (( ${#db_hits[@]} > 0 )); then
  if [[ "${INSTALL_ALLOW_DB_RESTART:-}" == 1 ]]; then
    echo "INSTALL_ALLOW_DB_RESTART=1: recreating ${db_hits[*]}; apps lose Inngest for about two minutes."
  else
    echo "Refusing to deploy: it would recreate ${db_hits[*]} under a running Inngest." >&2
    echo "Nothing was changed (${LIVE} and its .env included). If the restart is deliberate, rerun with INSTALL_ALLOW_DB_RESTART=1." >&2
    exit 1
  fi
fi

# Validated from the staged directory, under the live project's name so the one-off container
# joins the live network and volumes instead of creating new ones.
project="$(staged config | sed -n 's/^name: //p' | head -1)"
mkdir -p "${STAGE}/status"
if ! validate_out="$(dc -f "${STAGE}/docker-compose.yml" --env-file "${STAGE}/.env" --project-directory "$STAGE" -p "${project:-inngest}" \
    run --rm --no-deps -T caddy caddy validate "${CADDY_ARGS[@]}" 2>&1)"; then
  printf '%s\n' "$validate_out" >&2
  echo "caddy validate rejected the staged ${CADDYFILE}: nothing was changed and caddy keeps serving its old config." >&2
  exit 1
fi
echo "caddy validate: ok"

# Publish: the staged tree over the live one, same excludes as install.sh's push, then .env.
rsync -a --delete --exclude-from="${STAGE}/scripts/deploy-excludes.txt" "${STAGE}/" "${LIVE}/"
cp -p "${STAGE}/.env" "${LIVE}/.env"
echo "Published ${STAGE} to ${LIVE}."

caddy_changed=0
if ! cmp -s "$CADDYFILE" "$APPLIED"; then caddy_changed=1; fi

dc up -d

caddy_new=0
if [[ " ${recreate} ${create} " == *" caddy "* ]]; then caddy_new=1; fi
reloaded=none
if (( caddy_changed && !caddy_new )); then
  # The directory mount already shows the container the new file. A failed load leaves the
  # old config serving.
  if ! dc exec -T caddy caddy reload "${CADDY_ARGS[@]}"; then
    echo "caddy reload failed; caddy keeps serving its old config." >&2
    exit 1
  fi
  reloaded=caddy
fi
cp "$CADDYFILE" "$APPLIED"

# A recreated redis or postgres leaves a running inngest on dead pooled connections: minutes later
# the executor gets "connection reset by peer", exits 1 and Docker restarts it, a second outage
# (HOMEINFRA-934). So inngest is restarted here, once the databases are healthy. `restart`, not
# `up --force-recreate`: the same container with the config `up -d` just applied, only the process
# starts over. An inngest the plan recreates or creates already starts after them.
restarted=none
if (( ${#db_hits[@]} > 0 )) && [[ " ${recreate} ${create} " != *" inngest "* ]]; then
  for svc in "${db_hits[@]}"; do wait_healthy "$svc"; done
  dc restart inngest
  wait_healthy inngest
  restarted="inngest (after db recreate)"
fi

dc exec -T inngest inngest alpha doctor healthcheck

# Nightly jobs, installed idempotently (re-running replaces each job's line, never duplicates it).
chmod +x scripts/nightly-maintenance.sh scripts/backup-pg.sh scripts/pg-retention.sh
# Root's crontab (why, and the empty-crontab trap: scripts/lib/cron.sh).
# shellcheck source=SCRIPTDIR/lib/cron.sh
. scripts/lib/cron.sh
# Retention and backup were two lines (03:30 and 03:00) that overlapped every night on the
# CPU-capped box; one job now runs them in order (HOMEINFRA-913).
remove_cron /opt/inngest/scripts/backup-pg.sh
remove_cron /opt/inngest/scripts/pg-retention.sh
ensure_cron /opt/inngest/scripts/nightly-maintenance.sh "0 3 * * * /opt/inngest/scripts/nightly-maintenance.sh >> /var/log/inngest-nightly.log 2>&1"

echo "Recreated: ${recreate:-none}. Created: ${create:-none}. Reloaded: ${reloaded}. Restarted: ${restarted}."

# Through Caddy, from the box itself. The domain is the only value read from .env.
domain=""
if [[ -f .env ]]; then domain="$(sed -n 's/^INNGEST_DOMAIN=//p' .env | tail -1 | tr -d "\"'")"; fi
domain="${domain:-inngest.example.com}"
code=000
for (( try = 1; try <= ${DEPLOY_HEALTH_TRIES:-30}; try++ )); do
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 --resolve "${domain}:443:127.0.0.1" "https://${domain}/health" 2>/dev/null)" || true
  if [[ "$code" == 200 ]]; then break; fi
  sleep 2
done
if [[ "$code" == 200 ]]; then
  echo "Health: https://${domain}/health answered 200."
elif [[ " ${create} " == *" caddy "* ]]; then
  # A first caddy (fresh provision) may still be waiting on DNS or its first certificate.
  echo "WARNING: https://${domain}/health answered ${code}; caddy is new and may still be waiting on DNS or its certificate." >&2
else
  echo "https://${domain}/health answered ${code}, not 200." >&2
  exit 1
fi

echo "Stack is up on this host."
