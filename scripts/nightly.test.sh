#!/usr/bin/env bash
# Guards for the nightly backup and its ordering (HOMEINFRA-912, HOMEINFRA-913).
# Stubs docker, df and the child scripts, so no VPS, Docker or Postgres is needed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
others() { # files in $1/backups not matching the kept prefix $2 (dotfiles included)
  find "$1/backups" -mindepth 1 ! -name "$2*" | sed 's#.*/##'
}
count_dumps() { ls -1 "$1"/backups/inngest-*.sql.gz 2>/dev/null | wc -l | tr -d ' '; }

mkdir -p "$TMP/bin"
# docker stub: `docker compose exec ... pg_dump` prints a fake dump, or fails on DUMP_FAIL=1.
cat >"$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
[ "${DUMP_FAIL:-0}" = 1 ] && { echo "pg_dump: boom" >&2; exit 1; }
echo "-- fake dump"
EOF
# df stub: reports DF_AVAIL_KB free (POSIX -Pk layout).
cat >"$TMP/bin/df" <<'EOF'
#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "/dev/root 60000000 1 ${DF_AVAIL_KB:-50000000} 1% /"
EOF
chmod +x "$TMP/bin/docker" "$TMP/bin/df"

new_box() { # fresh INNGEST_DIR with N old dumps, oldest first
  local d="$TMP/box$1" n="$2" k
  rm -rf "$d"; mkdir -p "$d/backups"
  k=1
  while [ "$k" -le "$n" ]; do # not seq: BSD `seq 1 0` counts down
    echo "old dump $k" > "$d/backups/inngest-2026120${k}-030000.sql.gz"
    touch -t "2026120${k}0300" "$d/backups/inngest-2026120${k}-030000.sql.gz"
    k=$((k + 1))
  done
  echo "$d"
}
run_backup() { PATH="$TMP/bin:$PATH" INNGEST_DIR="$1" bash "$ROOT/scripts/backup-pg.sh"; }

# 1. Prune happens before the dump and leaves exactly 2 (newest old one + tonight's).
d=$(new_box 1 5)
out=$(run_backup "$d")
[ "$(count_dumps "$d")" = 2 ] || fail "expected 2 dumps after backup, got $(count_dumps "$d")"
[ -f "$d/backups/inngest-20261205-030000.sql.gz" ] || fail "newest old dump must be kept"
[[ "$out" == *"pruned"*"Wrote"* ]] || fail "prune must be logged before the write"
pass "prunes before dumping and keeps 2"

# 2. First run on an empty box writes one dump.
d=$(new_box 2 0)
run_backup "$d" >/dev/null
[ "$(count_dumps "$d")" = 1 ] || fail "expected 1 dump on an empty box"
pass "first run writes one dump"

# 3. Not enough room: refuses, writes nothing, exits non-zero.
d=$(new_box 3 2)
if DF_AVAIL_KB=1000 run_backup "$d" 2>"$TMP/err"; then fail "must refuse with 1 MB free"; fi
grep -q REFUSING "$TMP/err" || fail "refusal must say REFUSING"
[ -z "$(others "$d" inngest-2026120)" ] || fail "refusal must write nothing: $(others "$d" inngest-2026120)"
pass "refuses to dump without room"

# 4. A failed pg_dump leaves no partial and no new dump.
d=$(new_box 4 1)
if DUMP_FAIL=1 run_backup "$d" 2>/dev/null; then fail "a failed dump must exit non-zero"; fi
[ -z "$(others "$d" inngest-20261201)" ] || fail "failed dump left files: $(others "$d" inngest-20261201)"
pass "failed dump leaves nothing behind"

# 5. nightly-maintenance runs retention, then backup, and keeps going if retention fails.
d="$TMP/nightly"; mkdir -p "$d/scripts"
printf '#!/usr/bin/env bash\necho retention >> "%s/order"; exit "${RET_RC:-0}"\n' "$d" > "$d/scripts/pg-retention.sh"
printf '#!/usr/bin/env bash\necho backup >> "%s/order"\n' "$d" > "$d/scripts/backup-pg.sh"
chmod +x "$d/scripts/"*.sh
nightly() { INNGEST_DIR="$d" NIGHTLY_LOCK="$d/lock" RETENTION_LOG="$d/r.log" BACKUP_LOG="$d/b.log" bash "$ROOT/scripts/nightly-maintenance.sh"; }
nightly >/dev/null
[ "$(tr '\n' ' ' < "$d/order")" = "retention backup " ] || fail "order was: $(cat "$d/order")"
rm -f "$d/order"
if RET_RC=3 nightly >/dev/null; then fail "a failed retention must make the night exit non-zero"; fi
[ "$(tr '\n' ' ' < "$d/order")" = "retention backup " ] || fail "backup must still run after a failed retention"
pass "retention then backup, backup survives a failed retention"

# 6. The bootstrap installs one nightly line and removes the two old ones.
b="$ROOT/scripts/remote-bootstrap.sh"
grep -q 'ensure_cron /opt/inngest/scripts/nightly-maintenance.sh' "$b" || fail "nightly job not installed"
grep -q 'remove_cron /opt/inngest/scripts/backup-pg.sh' "$b" || fail "old backup line not removed"
grep -q 'remove_cron /opt/inngest/scripts/pg-retention.sh' "$b" || fail "old retention line not removed"
! grep -q 'ensure_cron /opt/inngest/scripts/backup-pg.sh\|ensure_cron /opt/inngest/scripts/pg-retention.sh' "$b" || fail "old lines still installed"
pass "bootstrap installs one nightly line"

echo "all nightly tests passed"
