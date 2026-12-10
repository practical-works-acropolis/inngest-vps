#!/usr/bin/env bash
# Guards for the crontab helpers (scripts/lib/cron.sh, HOMEINFRA-912). Stubs `crontab` and
# `sudo` on PATH, then replays the remove_cron/ensure_cron calls exactly as remote-bootstrap.sh
# makes them, so a change to either file is covered. No VPS needed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

mkdir -p "$TMP/bin"
# crontab stub: one file per user (CRON_WHO=root under sudo). `-l` on a user with no crontab
# fails like the real one; `-` replaces it with stdin (empty stdin = empty crontab), reading
# all of stdin first like the real one, since the helpers pipe `-l` into `-` for the same user.
cat >"$TMP/bin/crontab" <<'EOF'
#!/usr/bin/env bash
f="$CRON_DIR/${CRON_WHO:-user}"
case "$1" in
  -l) [ -f "$f" ] || { echo "no crontab for ${CRON_WHO:-user}" >&2; exit 1; }; cat "$f" ;;
  -) cat >"$f.new"; mv "$f.new" "$f" ;;
  *) echo "crontab stub: unsupported $*" >&2; exit 2 ;;
esac
EOF
cat >"$TMP/bin/sudo" <<'EOF'
#!/usr/bin/env bash
CRON_WHO=root exec "$@"
EOF
chmod +x "$TMP/bin/crontab" "$TMP/bin/sudo"
export PATH="$TMP/bin:$PATH" CRON_DIR="$TMP/cron"

NIGHTLY='0 3 * * * /opt/inngest/scripts/nightly-maintenance.sh >> /var/log/inngest-nightly.log 2>&1'
OLD_BACKUP='0 3 * * * /opt/inngest/scripts/backup-pg.sh >> /var/log/inngest-pg-backup.log 2>&1'
OLD_RETENTION='30 3 * * * /opt/inngest/scripts/pg-retention.sh >> /var/log/inngest-pg-retention.log 2>&1'

# The bootstrap's own cron calls, run under its own shell flags.
CALLS="$(grep -E '^(remove_cron|ensure_cron) ' "$ROOT/scripts/remote-bootstrap.sh")"
[ "$(printf '%s\n' "$CALLS" | wc -l | tr -d ' ')" -ge 3 ] || fail "found no cron calls in remote-bootstrap.sh"
run_bootstrap_cron() {
  bash -c 'set -euo pipefail; . "$1"; eval "$2"' _ "${CRON_LIB:-$ROOT/scripts/lib/cron.sh}" "$CALLS"
}
reset() { rm -rf "$CRON_DIR"; mkdir -p "$CRON_DIR"; }
root_is() { # <expected content> <label>
  local got; got="$(cat "$CRON_DIR/root" 2>/dev/null || true)"
  [ "$got" = "$1" ] || fail "$2: root crontab is [$got], expected [$1]"
}

# 1. The live box before 2026-12-10: root held exactly the two old lines. Removing both empties
#    the crontab, which is the case that installed nothing.
reset; printf '%s\n%s\n' "$OLD_BACKUP" "$OLD_RETENTION" >"$CRON_DIR/root"
run_bootstrap_cron || fail "bootstrap cron calls failed on the old two-line crontab"
root_is "$NIGHTLY" "old two-line crontab"
pass "old two-line crontab becomes exactly the nightly line"

# 2. A fresh box: no crontab for root or the user at all.
reset
run_bootstrap_cron || fail "bootstrap cron calls failed with no crontab"
root_is "$NIGHTLY" "no crontab"
pass "a box with no crontab gets the nightly line"

# 3. Re-running is idempotent: still one line.
run_bootstrap_cron || fail "second run failed"
root_is "$NIGHTLY" "second run"
pass "re-running does not duplicate the line"

# 4. Root's unrelated lines survive.
reset; printf '%s\n%s\n' '15 4 * * * /usr/local/bin/other-job' "$OLD_BACKUP" >"$CRON_DIR/root"
run_bootstrap_cron || fail "failed with an unrelated root line"
root_is "$(printf '%s\n%s' '15 4 * * * /usr/local/bin/other-job' "$NIGHTLY")" "unrelated line"
pass "unrelated root lines are kept"

# 5. Old lines in the login user's crontab (the pre-FACT-1675 location) are removed.
reset; printf '%s\n' "$OLD_RETENTION" >"$CRON_DIR/user"
run_bootstrap_cron || fail "failed with an old user crontab line"
[ -z "$(cat "$CRON_DIR/user")" ] || fail "user crontab still holds [$(cat "$CRON_DIR/user")]"
root_is "$NIGHTLY" "user crontab case"
pass "old lines in the user's crontab are removed"

echo "all cron tests passed"
