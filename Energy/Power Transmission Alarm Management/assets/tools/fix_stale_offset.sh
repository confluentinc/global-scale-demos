#!/bin/bash
# Auto-heals the exact failure diagnosed on 2026-09-25: if Cassandra restarts
# (OS patch, manual action, AWS maintenance, etc.) the commit-log segment the
# connector was mid-way through reading can be rotated away, leaving
# commitlog_offset.properties pointing at a file that no longer exists.
# Debezium then just sits idle forever with no error. This checks ONLY that
# specific condition and clears ONLY the commitlog offset if so - it
# deliberately never touches snapshot_offset.properties, since clearing that
# triggers a full historical re-snapshot (a real multi-hour incident earlier
# today) and is not needed to fix a stale commit-log position.
set -euo pipefail
OFFSET_FILE=/var/lib/debezium/offsets/commitlog_offset.properties
LOG=/root/debezium-cassandra/debezium.log

[ -f "$OFFSET_FILE" ] || exit 0

stale=0
while IFS="=" read -r key val; do
  [ -z "${val:-}" ] && continue
  seg=$(echo "$val" | cut -d: -f1 | sed "s/\\\\//g")
  if [ ! -f "/var/lib/cassandra/cdc_raw/$seg" ] && [ ! -f "/var/lib/cassandra/commitlog/$seg" ]; then
    stale=1
  fi
done < <(grep "=" "$OFFSET_FILE" || true)

if [ "$stale" = "1" ]; then
  echo "$(date -u +%FT%TZ) [fix_stale_offset] stale commit-log offset detected (referenced segment missing after a Cassandra restart) - clearing commitlog_offset.properties only, resuming CDC from current position" >> "$LOG"
  rm -f "$OFFSET_FILE"
fi
