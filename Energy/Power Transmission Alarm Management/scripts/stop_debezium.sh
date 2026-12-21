#!/bin/bash
# Stop the Debezium Cassandra CDC connector cleanly.
#
# The connector runs as debezium-cdc.service (see
# /etc/systemd/system/debezium-cdc.service on the VM), so we stop it the
# same way systemd itself would - via `systemctl stop`, which sends SIGTERM
# to the JVM and lets it shut down gracefully - rather than killing the java
# process directly.
#
# Usage: sudo ./stop_debezium.sh   (or just ./stop_debezium.sh - it will
# invoke sudo itself for the systemctl call)

set -euo pipefail

SERVICE=debezium-cdc.service

echo "Stopping ${SERVICE} (Debezium Cassandra CDC connector)..."
sudo systemctl stop "$SERVICE"

sleep 1
STATE=$(systemctl is-active "$SERVICE" || true)
echo "${SERVICE} is now: ${STATE}"

if [ "$STATE" = "inactive" ]; then
    echo "Debezium connector stopped successfully."
else
    echo "WARNING: connector did not stop cleanly (state=${STATE})." >&2
    echo "Check: systemctl status ${SERVICE}" >&2
    exit 1
fi
