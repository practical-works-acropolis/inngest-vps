#!/usr/bin/env bash
# Runs ON the Lightsail VPS (called by install.sh over SSH).
set -euo pipefail

cd /opt/inngest

if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi

mkdir -p backups scripts status

dc() {
  if docker info >/dev/null 2>&1; then
    docker compose "$@"
  else
    sudo docker compose "$@"
  fi
}

dc pull
dc up -d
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

echo "Stack is up on this host."
