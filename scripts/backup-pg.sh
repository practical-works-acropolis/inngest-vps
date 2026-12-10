#!/usr/bin/env bash
# Nightly Postgres backup. Run by nightly-maintenance.sh, after retention (HOMEINFRA-913).
#
# The dumps sit on the same disk as the database. Keeping 14 of them (~2.2 GB each) filled
# that disk to 95% by 2026-12-10, and the old order (dump first, prune after) needed room for
# one extra dump at 03:00 every night (HOMEINFRA-912). So: prune first, keep KEEP in all,
# refuse to dump without room, and write to a partial file so a failed dump is never
# mistaken for the newest good one.

set -euo pipefail

cd "${INNGEST_DIR:-/opt/inngest}"

KEEP=2                       # local dumps after tonight's lands, tonight's included
MIN_FREE_BYTES=$((1024 * 1024 * 1024))

mkdir -p backups

# Newest first. Only completed dumps match: partial files start with a dot.
dumps=()
while IFS= read -r f; do dumps+=("$f"); done < <(ls -1t backups/inngest-*.sql.gz 2>/dev/null || true)

# Prune BEFORE dumping: keep KEEP-1, tonight's dump makes KEEP.
i=0
for f in ${dumps[@]+"${dumps[@]}"}; do
  i=$((i + 1))
  if [ "$i" -ge "$KEEP" ]; then rm -f -- "$f"; echo "pruned $f"; fi
done

# Need room for one dump the size of the last one, plus half again; never less than 1 GB.
last_bytes=0
if [ "${#dumps[@]}" -gt 0 ]; then last_bytes=$(wc -c < "${dumps[0]}" | tr -d ' '); fi
need=$((last_bytes + last_bytes / 2))
if [ "$need" -lt "$MIN_FREE_BYTES" ]; then need=$MIN_FREE_BYTES; fi
avail=$(( $(df -Pk backups | awk 'NR==2 {print $4}') * 1024 ))
if [ "$avail" -lt "$need" ]; then
  echo "REFUSING to dump: $((avail / 1048576)) MB free in backups/, need $((need / 1048576)) MB" >&2
  exit 1
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
FILE="backups/inngest-${STAMP}.sql.gz"
PARTIAL="backups/.inngest-${STAMP}.sql.gz.partial"
trap 'rm -f -- "$PARTIAL"' EXIT

docker compose exec -T postgres pg_dump -U inngest inngest </dev/null | gzip > "$PARTIAL"
mv -- "$PARTIAL" "$FILE"
trap - EXIT

echo "Wrote ${FILE} ($(du -h "$FILE" | cut -f1))"
