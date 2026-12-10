#!/usr/bin/env bash
# Crontab helpers for remote-bootstrap.sh. The nightly jobs live in ROOT's crontab: they run
# `docker compose`, and the login user is not in the docker group (and cannot write /var/log),
# so in its crontab they failed every night, silently (found 2026-10-08, FACT-1675).
#
# Callers run under `set -euo pipefail`. `grep -v` exits 1 when it prints nothing, which is
# exactly what happens on an empty crontab, so every filter below is `|| true`-guarded INSIDE
# the group that feeds `crontab -`. Unguarded, the 2026-12-10 deploy emptied root's crontab:
# remove_cron left it empty, the grep in ensure_cron then failed, pipefail killed the group
# before its echo, and `sudo crontab -` installed nothing (HOMEINFRA-912).

_cron_without() { # <pattern> <crontab cmd...>: that crontab minus lines containing pattern
  local pattern="$1"; shift
  "$@" -l 2>/dev/null | grep -vF -- "$pattern" || true
}

ensure_cron() { # <script path> <cron line>: root gets exactly one line for that script
  _cron_without "$1" crontab | crontab - 2>/dev/null || true
  { _cron_without "$1" sudo crontab; echo "$2"; } | sudo crontab -
}

remove_cron() { # <script path>: drops that script's line from both crontabs
  _cron_without "$1" crontab | crontab - 2>/dev/null || true
  _cron_without "$1" sudo crontab | sudo crontab -
}
