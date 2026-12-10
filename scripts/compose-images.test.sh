#!/usr/bin/env bash
# Every image in docker-compose.yml is pinned: a digest, or an exact version tag (HOMEINFRA-913).
# A floating tag (2-alpine, 17-alpine, 7-alpine, latest) lets `docker compose pull` in
# remote-bootstrap.sh fetch a new build on any deploy and recreate that container, which on
# 2026-12-10 restarted Postgres and Redis under a running Inngest.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE="${COMPOSE_FILE_UNDER_TEST:-$ROOT/docker-compose.yml}"
bad=0; n=0
while IFS= read -r ref; do
  n=$((n+1))
  if [[ "$ref" == *@sha256:* ]]; then
    [[ "$ref" =~ @sha256:[0-9a-f]{64}$ ]] || { echo "FAIL: malformed digest: $ref" >&2; bad=1; }
    continue
  fi
  tag="${ref##*:}"; [[ "$ref" == *:* ]] || tag=latest
  # Exact version: v1.46.0, 2026.6.1. Anything shorter or named (latest, 17-alpine) floats.
  if [[ ! "$tag" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "FAIL: floating image tag, pin it by digest or exact version: $ref" >&2; bad=1
  fi
done < <(sed -nE 's/^[[:space:]]+image:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' "$COMPOSE")
(( n > 0 )) || { echo "FAIL: no image: lines found in $COMPOSE" >&2; exit 1; }
(( bad == 0 )) || exit 1
echo "compose image tests passed ($n images pinned)"
