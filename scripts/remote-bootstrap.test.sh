#!/usr/bin/env bash
# A deploy touches only what changed (HOMEINFRA-933): remote-bootstrap.sh reads the
# `up -d --dry-run` plan, refuses a postgres/redis recreate without INSTALL_ALLOW_DB_RESTART=1,
# validates the Caddyfile before anything moves, and reloads caddy in place on a Caddyfile-only
# change. docker, curl, sleep, crontab and sudo are stubs; the "box" is a temp copy of the repo.
#   ./scripts/remote-bootstrap.test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok - $*"; }

mkdir -p "$TMP/bin"
# docker stub: answers the compose calls remote-bootstrap.sh makes and logs each one.
# PLAN is what `up -d --dry-run` prints (on stderr, like compose). `caddy validate` fails
# when the box's caddy/Caddyfile contains INVALID.
cat >"$TMP/bin/docker" <<'EOF'
#!/usr/bin/env bash
[ "$1" = info ] && exit 0
shift # compose
printf '%s\n' "$*" >>"$CALLS"
case "$*" in
  "up -d --dry-run") printf '%s\n' "$PLAN" >&2 ;;
  "config --services") printf 'caddy\ninngest\npostgres\nredis\n' ;;
  "run --rm --no-deps -T caddy caddy validate "*)
    if grep -q INVALID caddy/Caddyfile; then echo "Error: adapting config using caddyfile: unrecognized directive: INVALID" >&2; exit 1; fi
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
export PATH="$TMP/bin:$PATH" DEPLOY_HEALTH_TRIES=2

line() { printf ' DRY-RUN MODE -  Container inngest-%s-1  %s\n' "$1" "$2"; }
ALL_RUNNING="$(line caddy Running; line inngest Running; line postgres Running; line redis Running)"

BOX="$TMP/box"
new_box() { # a deployed box whose running caddy last loaded the repo's Caddyfile
  rm -rf "$BOX"; mkdir -p "$BOX"
  cp -R "$ROOT/scripts" "$ROOT/caddy" "$ROOT/docker-compose.yml" "$BOX/"
  printf 'INNGEST_DOMAIN=inngest.example.test\n' >"$BOX/.env"
  mkdir -p "$BOX/.deploy-state"
  cp "$BOX/caddy/Caddyfile" "$BOX/.deploy-state/Caddyfile.applied"
  export CALLS="$TMP/calls"; : >"$CALLS"
}
deploy() { # deploy [env...]: runs the bootstrap on the box, sets OUT and RC
  set +e
  OUT="$(cd "$BOX" && env INNGEST_DIR="$BOX" "$@" bash "$BOX/scripts/remote-bootstrap.sh" 2>&1)"
  RC=$?
  set -e
}
called() { grep -qxF -- "$1" "$CALLS"; }
reloaded() { grep -q '^exec -T caddy caddy reload ' "$CALLS"; }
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
pass "no-change deploy recreates and reloads nothing"

# 2. Caddyfile only: validated, then reloaded in place, no container recreated.
new_box; echo "# a change" >>"$BOX/caddy/Caddyfile"
PLAN="$ALL_RUNNING" deploy
[ "$RC" = 0 ] || fail "Caddyfile-only deploy failed: $OUT"
called "run --rm --no-deps -T caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile" || fail "Caddyfile not validated"
called "exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile" || fail "caddy not reloaded"
[ "$(grep -n 'caddy validate' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'caddy reload' "$CALLS" | cut -d: -f1)" ] || fail "reload ran before validate"
has "Recreated: none. Created: none. Reloaded: caddy." "Caddyfile only"
cmp -s "$BOX/caddy/Caddyfile" "$BOX/.deploy-state/Caddyfile.applied" || fail "applied Caddyfile not recorded"
pass "Caddyfile-only deploy validates and reloads caddy, recreates nothing"

# 3. A plan that recreates postgres and redis is refused before any container changes.
new_box; PLAN="$(line caddy Running; line inngest Running; line postgres Recreate; line redis Recreate)" deploy
[ "$RC" != 0 ] || fail "db recreate was not refused: $OUT"
has "would recreate postgres redis" "db refused"
has "INSTALL_ALLOW_DB_RESTART=1" "db refused"
! called "up -d" || fail "db refused: up -d ran anyway"
! reloaded || fail "db refused: caddy reloaded anyway"
pass "postgres/redis recreate refused without the flag"

# 4. The same plan with the flag goes ahead and says what it recreated.
new_box; PLAN="$(line caddy Running; line inngest Running; line postgres Recreate; line redis Running)" deploy INSTALL_ALLOW_DB_RESTART=1
[ "$RC" = 0 ] || fail "db recreate with the flag failed: $OUT"
called "up -d" || fail "flagged deploy did not run up -d"
has "Recreated: postgres. Created: none." "db allowed"
pass "postgres recreate allowed with INSTALL_ALLOW_DB_RESTART=1"

# 5. An invalid Caddyfile fails the deploy before anything changes; the old config keeps serving.
new_box; echo "INVALID" >>"$BOX/caddy/Caddyfile"
PLAN="$ALL_RUNNING" deploy
[ "$RC" != 0 ] || fail "invalid Caddyfile deployed: $OUT"
has "caddy validate rejected" "invalid Caddyfile"
! called "up -d" || fail "invalid Caddyfile: up -d ran anyway"
! reloaded || fail "invalid Caddyfile: caddy reloaded anyway"
! grep -q INVALID "$BOX/.deploy-state/Caddyfile.applied" || fail "invalid Caddyfile recorded as applied"
pass "invalid Caddyfile fails the deploy, old config kept"

# 6. A changed Caddyfile on a caddy the plan recreates needs no reload.
new_box; echo "# a change" >>"$BOX/caddy/Caddyfile"
PLAN="$(line caddy Recreate; line inngest Running; line postgres Running; line redis Running)" deploy
[ "$RC" = 0 ] || fail "caddy recreate deploy failed: $OUT"
has "Recreated: caddy. Created: none. Reloaded: none." "caddy recreated"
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

echo "remote bootstrap tests passed"
