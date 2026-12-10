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
started="$(date -u +%FT%TZ)"
echo "$started retention start"
scripts/pg-retention.sh >> "${RETENTION_LOG:-/var/log/inngest-pg-retention.log}" 2>&1 \
  || { rc=$?; echo "$(date -u +%FT%TZ) retention FAILED (exit $rc)"; }
echo "$(date -u +%FT%TZ) backup start"
scripts/backup-pg.sh >> "${BACKUP_LOG:-/var/log/inngest-pg-backup.log}" 2>&1 \
  || { rc=$?; echo "$(date -u +%FT%TZ) backup FAILED (exit $rc)"; }
finished="$(date -u +%FT%TZ)"
echo "$finished nightly maintenance done (exit $rc)"

# Status for the cockpit (FACT-2353): Caddy serves status/nightly.json read-only at
# GET /status.json, gated like /metrics. Every value is a number, a timestamp or a dump
# file name, so nothing here needs JSON escaping, and nothing here may ever be a secret.
# Written to a temp name and renamed, so a reader never sees half a file.
write_status() {
  local disk_pct newest="" newest_bytes=0 count=0 f
  disk_pct=$(df -P "${STATUS_DISK:-/}" | awk 'NR==2 {gsub("%", "", $5); print $5}')
  case "$disk_pct" in ''|*[!0-9]*) disk_pct=null ;; esac
  for f in backups/inngest-*.sql.gz; do [ -e "$f" ] && count=$((count + 1)); done
  # shellcheck disable=SC2012 # dump names are ours (backup-pg.sh), and checked just below
  newest=$(ls -1t backups/inngest-*.sql.gz 2>/dev/null | head -n 1 || true)
  case "${newest##*/}" in *[!A-Za-z0-9._-]*) newest="" ;; esac # never emit a name needing escapes
  if [ -n "$newest" ]; then newest_bytes=$(wc -c < "$newest" | tr -d ' '); fi
  mkdir -p status
  printf '{"schema":1,"written_at":"%s","disk":{"mount":"%s","used_pct":%s},"nightly":{"started_at":"%s","finished_at":"%s","exit":%d},"dumps":{"count":%d,"newest":%s,"newest_bytes":%d}}\n' \
    "$finished" "${STATUS_DISK:-/}" "$disk_pct" "$started" "$finished" "$rc" "$count" \
    "$( [ -n "$newest" ] && printf '"%s"' "${newest##*/}" || printf null)" "$newest_bytes" \
    > status/.nightly.json.tmp && mv -f status/.nightly.json.tmp status/nightly.json
}
write_status || echo "$(date -u +%FT%TZ) status write FAILED"
exit "$rc"
