#!/usr/bin/env bash
# A deploy touches only what changed (HOMEINFRA-933). install.sh stages the tree and .env under
# /opt/inngest/.deploy-state/next; remote-bootstrap.sh reads the `up -d --dry-run` plan of the
# staged files, refuses a postgres/redis recreate without INSTALL_ALLOW_DB_RESTART=1 and validates
# the staged Caddyfile, all before /opt/inngest changes; then it publishes and reloads caddy in
# place on a Caddyfile-only change. docker, curl, sleep, crontab and sudo are stubs; the "box" is
# a temp dir. The last section runs install.sh itself, with ssh and rsync mapped onto that dir.
#   ./scripts/remote-bootstrap.test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }
REAL_RSYNC="$(command -v rsync)"

mkdir -p "$TMP/bin"
# docker stub: answers the compose calls remote-bootstrap.sh makes and logs each one, minus
# the global -f/--env-file/--project-directory/-p options (the validate's project directory
# goes to $TMP/validate.pd). PLAN is what `up -d --dry-run` prints (on stderr, like compose).
# `caddy validate` fails when the Caddyfile in its project directory contains INVALID.
# `ps -q <svc>` answers cid-<svc>; `inspect` of it logs `health <svc>` and answers healthy,
# or DB_HEALTH for postgres and redis.
cat >"$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
[ "$1" = info ] && exit 0
if [ "$1" = inspect ]; then
  svc="${*: -1}"; svc="${svc#cid-}"
  printf 'health %s\n' "$svc" >>"$CALLS"
  case "$svc" in postgres|redis) echo "${DB_HEALTH:-healthy}" ;; *) echo healthy ;; esac
  exit 0
fi
shift # compose
pd="$PWD"
while [[ "${1:-}" == -* ]]; do
  case "$1" in
    --project-directory) pd="$2"; shift 2 ;;
    -f|--env-file|-p) shift 2 ;;
    *) break ;;
  esac
done
printf '%s\n' "$*" >>"$CALLS"
case "$*" in
  "up -d --dry-run") printf '%s\n' "$PLAN" >&2 ;;
  "config --services") printf 'caddy\ninngest\npostgres\nredis\n' ;;
  config) printf 'name: inngest\nservices: {}\n' ;;
  "ps -q "*) printf 'cid-%s\n' "${*: -1}" ;;
  "run --rm --no-deps -T caddy caddy validate "*)
    printf '%s\n' "$pd" >"$TEST_TMP/validate.pd"
    if grep -q INVALID "$pd/caddy/Caddyfile"; then echo "Error: adapting config using caddyfile: unrecognized directive: INVALID" >&2; exit 1; fi
    echo "Valid configuration" ;;
esac
exit 0
EOF
cat >"$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s' "${HEALTH_CODE:-200}"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/bin/sleep"
cat >"$TMP/bin/crontab" <<'EOF'
#!/usr/bin/env bash
[ "$1" = -l ] && exit 1
cat >/dev/null
EOF
printf '#!/usr/bin/env bash\nexec "$@"\n' >"$TMP/bin/sudo"
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH" DEPLOY_HEALTH_TRIES=2 TEST_TMP="$TMP"

line() { printf ' DRY-RUN MODE -  Container inngest-%s-1  %s\n' "$1" "$2"; }
ALL_RUNNING="$(line caddy Running; line inngest Running; line postgres Running; line redis Running)"

BOX="$TMP/box"
STAGE="$BOX/.deploy-state/next"
new_box() { # a deployed box whose running caddy last loaded the repo's Caddyfile, and a staged
            # copy of the same tree that each case then edits
  rm -rf "$BOX"; mkdir -p "$BOX/.deploy-state"
  cp -R "$ROOT/scripts" "$ROOT/caddy" "$ROOT/docker-compose.yml" "$BOX/"
  printf 'INNGEST_DOMAIN=inngest.example.test\n' >"$BOX/.env"
  cp "$BOX/caddy/Caddyfile" "$BOX/.deploy-state/Caddyfile.applied"
  mkdir -p "$STAGE"
  cp -R "$ROOT/scripts" "$ROOT/caddy" "$ROOT/docker-compose.yml" "$BOX/.env" "$STAGE/"
  export CALLS="$TMP/calls"; : >"$CALLS"; rm -f "$TMP/validate.pd"
}
deploy() { # deploy [env...]: runs the STAGED bootstrap, as install.sh does; sets OUT and RC
  set +e
  OUT="$(cd "$BOX" && env INNGEST_DIR="$BOX" "$@" bash "$STAGE/scripts/remote-bootstrap.sh" 2>&1)"
  RC=$?
  set -e
}
# Every file of the live tree with its checksum, .env included, the staging area left out.
snap() { (cd "$1" && find . -path ./.deploy-state -prune -o -type f -print | LC_ALL=C sort | while read -r f; do cksum "$f"; done); }
called() { grep -qxF -- "$1" "$CALLS"; }
reloaded() { grep -q '^exec -T caddy caddy reload ' "$CALLS"; }
restarts() { grep -c '^restart inngest$' "$CALLS" || true; }
at() { grep -nxF -- "$1" "$CALLS" | head -1 | cut -d: -f1; } # first line number of a call
has() { [[ "$OUT" == *"$1"* ]] || fail "$2: output lacks '$1':"$'\n'"$OUT"; }

# 0. The mount: caddy sees caddy/ as a directory, so a renamed-in file reaches the container.
grep -qE '^[[:space:]]+- \./caddy:/etc/caddy:ro$' "$ROOT/docker-compose.yml" || fail "caddy must mount ./caddy:/etc/caddy:ro"
! grep -q 'Caddyfile:/etc/caddy/Caddyfile' "$ROOT/docker-compose.yml" || fail "single-file Caddyfile mount is back"
[ -f "$ROOT/caddy/Caddyfile" ] || fail "caddy/Caddyfile missing"
pass "caddy mounts its config directory, not the file"

# 1. No change: nothing recreated, nothing reloaded, /health 200.
new_box; PLAN="$ALL_RUNNING" deploy
[ "$RC" = 0 ] || fail "no-change deploy failed: $OUT"
has "Plan: recreate [none], create [none]" "no change"
has "Recreated: none. Created: none. Reloaded: none." "no change"
has "/health answered 200" "no change"
! reloaded || fail "no-change deploy reloaded caddy"
[ "$(restarts)" = 0 ] || fail "no-change deploy restarted inngest"
has "Restarted: none." "no change"
pass "no-change deploy recreates and reloads nothing"

# 2. Caddyfile only: validated, then reloaded in place, no container recreated.
new_box; echo "# a change" >>"$STAGE/caddy/Caddyfile"
PLAN="$ALL_RUNNING" deploy
[ "$RC" = 0 ] || fail "Caddyfile-only deploy failed: $OUT"
called "run --rm --no-deps -T caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile" || fail "Caddyfile not validated"
called "exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile" || fail "caddy not reloaded"
[ "$(grep -n 'caddy validate' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'caddy reload' "$CALLS" | cut -d: -f1)" ] || fail "reload ran before validate"
has "Recreated: none. Created: none. Reloaded: caddy." "Caddyfile only"
[ "$(restarts)" = 0 ] || fail "Caddyfile-only deploy restarted inngest"
[ "$(cat "$TMP/validate.pd")" = "$STAGE" ] || fail "validate did not read the staged Caddyfile"
cmp -s "$STAGE/caddy/Caddyfile" "$BOX/caddy/Caddyfile" || fail "staged Caddyfile not published"
cmp -s "$BOX/caddy/Caddyfile" "$BOX/.deploy-state/Caddyfile.applied" || fail "applied Caddyfile not recorded"
pass "Caddyfile-only deploy validates and reloads caddy, recreates nothing"

# 3. A plan that recreates postgres and redis is refused before any container changes.
new_box; echo "# a change" >>"$STAGE/caddy/Caddyfile"; echo "NEW_NAME=1" >>"$STAGE/.env"; before="$(snap "$BOX")"
PLAN="$(line caddy Running; line inngest Running; line postgres Recreate; line redis Recreate)" deploy
[ "$RC" != 0 ] || fail "db recreate was not refused: $OUT"
has "would recreate postgres redis" "db refused"
has "INSTALL_ALLOW_DB_RESTART=1" "db refused"
! called "up -d" || fail "db refused: up -d ran anyway"
! reloaded || fail "db refused: caddy reloaded anyway"
[ "$(snap "$BOX")" = "$before" ] || fail "db refused: the live tree or .env changed"
pass "postgres/redis recreate refused without the flag; live tree and .env unchanged"

# 4. The same plan with the flag goes ahead and says what it recreated.
new_box; PLAN="$(line caddy Running; line inngest Running; line postgres Recreate; line redis Running)" deploy INSTALL_ALLOW_DB_RESTART=1
[ "$RC" = 0 ] || fail "db recreate with the flag failed: $OUT"
called "up -d" || fail "flagged deploy did not run up -d"
[ "$(snap "$BOX")" = "$(snap "$STAGE")" ] || fail "flagged deploy did not publish the staged tree and .env"
has "Recreated: postgres. Created: none." "db allowed"
pass "postgres recreate allowed with INSTALL_ALLOW_DB_RESTART=1"

# 4b. A db recreate is followed by exactly one inngest restart, after the db is healthy
# (HOMEINFRA-934): a running inngest otherwise keeps dead pooled connections and crashes later.
[ "$(restarts)" = 1 ] || fail "db recreate: expected 1 inngest restart, got $(restarts)"
[ "$(at "up -d")" -lt "$(at "health postgres")" ] || fail "db health checked before up -d"
[ "$(at "health postgres")" -lt "$(at "restart inngest")" ] || fail "inngest restarted before postgres was healthy"
[ "$(at "restart inngest")" -lt "$(at "health inngest")" ] || fail "inngest health not awaited after the restart"
has "Restarted: inngest (after db recreate)." "db restart"
new_box; PLAN="$(line caddy Running; line inngest Running; line postgres Running; line redis Recreate)" deploy INSTALL_ALLOW_DB_RESTART=1
[ "$RC" = 0 ] || fail "redis recreate with the flag failed: $OUT"
[ "$(restarts)" = 1 ] || fail "redis recreate: expected 1 inngest restart, got $(restarts)"
[ "$(at "health redis")" -lt "$(at "restart inngest")" ] || fail "inngest restarted before redis was healthy"
pass "a db recreate restarts inngest once, after the db is healthy"

# 4c. An inngest the plan already recreates starts after the dbs; no second restart.
new_box; PLAN="$(line caddy Running; line inngest Recreate; line postgres Recreate; line redis Recreate)" deploy INSTALL_ALLOW_DB_RESTART=1
[ "$RC" = 0 ] || fail "db + inngest recreate failed: $OUT"
[ "$(restarts)" = 0 ] || fail "recreated inngest was restarted again"
has "Restarted: none." "inngest recreated"
pass "an inngest already in the recreate list is not restarted again"

# 4d. A db that never turns healthy stops the deploy without restarting inngest.
new_box; PLAN="$(line caddy Running; line inngest Running; line postgres Running; line redis Recreate)" deploy INSTALL_ALLOW_DB_RESTART=1 DB_HEALTH=starting DEPLOY_HEALTHY_TRIES=2
[ "$RC" != 0 ] || fail "deploy passed with an unhealthy redis: $OUT"
has "redis is not healthy (last status: starting)" "unhealthy db"
[ "$(restarts)" = 0 ] || fail "inngest restarted onto an unhealthy redis"
pass "an unhealthy db stops the deploy before inngest is restarted"

# 5. An invalid Caddyfile fails the deploy before anything changes; the old config keeps serving.
new_box; echo "INVALID" >>"$STAGE/caddy/Caddyfile"; echo "NEW_NAME=1" >>"$STAGE/.env"; before="$(snap "$BOX")"
PLAN="$ALL_RUNNING" deploy
[ "$RC" != 0 ] || fail "invalid Caddyfile deployed: $OUT"
has "caddy validate rejected" "invalid Caddyfile"
! called "up -d" || fail "invalid Caddyfile: up -d ran anyway"
! reloaded || fail "invalid Caddyfile: caddy reloaded anyway"
[ "$(snap "$BOX")" = "$before" ] || fail "invalid Caddyfile: the live tree or .env changed"
! grep -q INVALID "$BOX/.deploy-state/Caddyfile.applied" || fail "invalid Caddyfile recorded as applied"
pass "invalid Caddyfile fails the deploy, old config kept; live tree and .env unchanged"

# 6. A changed Caddyfile on a caddy the plan recreates needs no reload.
new_box; echo "# a change" >>"$STAGE/caddy/Caddyfile"
PLAN="$(line caddy Recreate; line inngest Running; line postgres Running; line redis Running)" deploy
[ "$RC" = 0 ] || fail "caddy recreate deploy failed: $OUT"
has "Recreated: caddy. Created: none. Reloaded: none." "caddy recreated"
[ "$(restarts)" = 0 ] || fail "caddy recreate restarted inngest"
! reloaded || fail "recreated caddy was also reloaded"
pass "a recreated caddy is not reloaded"

# 7. An unreadable plan is never read as "nothing to recreate".
new_box; PLAN="something compose never prints" deploy
[ "$RC" != 0 ] || fail "deployed on an unreadable plan: $OUT"
! called "up -d" || fail "unreadable plan: up -d ran anyway"
pass "unreadable dry-run plan refuses the deploy"

# 8. /health not 200 behind an existing caddy fails the deploy.
new_box; PLAN="$ALL_RUNNING" deploy HEALTH_CODE=502
[ "$RC" != 0 ] || fail "deploy passed with /health 502: $OUT"
has "answered 502, not 200" "health"
new_box; PLAN="$(line caddy Recreate; line inngest Running; line postgres Running; line redis Running)" deploy HEALTH_CODE=502
[ "$RC" != 0 ] || fail "deploy passed with /health 502 behind a recreated caddy: $OUT"
new_box; PLAN="$(line caddy Create; line inngest Create; line postgres Create; line redis Create)" deploy HEALTH_CODE=000
[ "$RC" = 0 ] || fail "a fresh provision must only warn while caddy waits on its certificate: $OUT"
has "WARNING: https://inngest.example.test/health answered 000" "fresh provision"
pass "/health other than 200 fails the deploy (a warning only for a brand-new caddy)"

# 9. install.sh end to end: ssh and rsync run locally, with /opt/inngest mapped to $REMOTE.
REMOTE="$TMP/remote"
cat >"$TMP/bin/ssh" <<'EOF'
#!/usr/bin/env bash
cmd="${*: -1}"
INNGEST_DIR="$FAKE_REMOTE" exec bash -c "${cmd//\/opt\/inngest/$FAKE_REMOTE}"
EOF
cat >"$TMP/bin/rsync" <<'EOF'
#!/usr/bin/env bash
args=()
for a in "$@"; do
  if [[ "$a" == *@*:* ]]; then a="${a#*:}"; a="${a/#\/opt\/inngest/$FAKE_REMOTE}"; fi
  args+=("$a")
done
exec "$REAL_RSYNC" "${args[@]}"
EOF
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync"
export FAKE_REMOTE="$REMOTE" REAL_RSYNC
install_run() { # install_run [env...]: a live box from the repo, then install.sh from an edited checkout
  rm -rf "$REMOTE" "$TMP/work"; mkdir -p "$REMOTE/.deploy-state"
  cp -R "$ROOT/scripts" "$ROOT/caddy" "$ROOT/docker-compose.yml" "$REMOTE/"
  printf 'INNGEST_DOMAIN=inngest.example.test\nPG_PASSWORD=pg-live-value-0003\n' >"$REMOTE/.env"
  cp "$REMOTE/caddy/Caddyfile" "$REMOTE/.deploy-state/Caddyfile.applied"
  cp -R "$ROOT" "$TMP/work"; rm -rf "$TMP/work/.git" "$TMP/work/.setup.local"
  cp "$REMOTE/.env" "$TMP/work/.env"; echo "NEW_NAME=1" >>"$TMP/work/.env"
  echo "# a change" >>"$TMP/work/caddy/Caddyfile"
  before="$(snap "$REMOTE")"
  export CALLS="$TMP/calls"; : >"$CALLS"
  set +e
  OUT="$(cd "$TMP/work" && env QUIET=1 "$@" bash scripts/install.sh 203.0.113.10 2>&1)"
  RC=$?
  set -e
}
PLAN="$(line caddy Running; line inngest Running; line postgres Recreate; line redis Running)" install_run
[ "$RC" != 0 ] || fail "install.sh: db recreate was not refused: $OUT"
has "would recreate postgres" "install.sh db refused"
[ "$(snap "$REMOTE")" = "$before" ] || fail "install.sh: a refused deploy changed the live tree or .env"
pass "install.sh: a refused db recreate leaves the live tree and .env byte-for-byte unchanged"

PLAN="$ALL_RUNNING" install_run
[ "$RC" = 0 ] || fail "install.sh: Caddyfile-only deploy failed: $OUT"
cmp -s "$TMP/work/caddy/Caddyfile" "$REMOTE/caddy/Caddyfile" || fail "install.sh: Caddyfile not published"
[ "$(grep -c '^NEW_NAME=' "$REMOTE/.env")" = 1 ] || fail "install.sh: .env not published"
[ -f "$REMOTE/.deploy-state/Caddyfile.applied" ] || fail "install.sh: publish deleted .deploy-state"
has "Reloaded: caddy." "install.sh Caddyfile only"
pass "install.sh: a passing deploy publishes the tree and .env, then reloads caddy"

echo "remote bootstrap tests passed"
