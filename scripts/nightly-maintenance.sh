#!/usr/bin/env bash
# Nightly maintenance: run-history retention, then the backup, one after the other.
# Installed in root's crontab on the VPS by remote-bootstrap.sh:
#   0 3 * * * /opt/inngest/scripts/nightly-maintenance.sh >> /var/log/inngest-nightly.log 2>&1
#
# These were two cron lines, backup at 03:00 and retention at 03:30. On the CPU-capped box
# the dump took ~1.5 h and retention ~3.5 h, so they overlapped every night (HOMEINFRA-913).
# Retention runs first so the dump does not carry rows it is about to delete. Each step
# keeps its own log. A night that is still running when the next one starts is skipped.

set -uo pipefail

cd "${INNGEST_DIR:-/opt/inngest}" || exit 1

LOCK="${NIGHTLY_LOCK:-/var/lock/inngest-nightly.lock}"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "$(date -u +%FT%TZ) previous nightly maintenance still running; skipping"
  exit 0
fi

rc=0
echo "$(date -u +%FT%TZ) retention start"
scripts/pg-retention.sh >> "${RETENTION_LOG:-/var/log/inngest-pg-retention.log}" 2>&1 \
  || { rc=$?; echo "$(date -u +%FT%TZ) retention FAILED (exit $rc)"; }
echo "$(date -u +%FT%TZ) backup start"
scripts/backup-pg.sh >> "${BACKUP_LOG:-/var/log/inngest-pg-backup.log}" 2>&1 \
  || { rc=$?; echo "$(date -u +%FT%TZ) backup FAILED (exit $rc)"; }
echo "$(date -u +%FT%TZ) nightly maintenance done (exit $rc)"
exit "$rc"
