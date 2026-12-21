#!/bin/bash
# =============================================================================
# Power Alarm Management Demo - EC2 host bootstrap
#
# Run via Terraform's remote-exec provisioner (terraform/ec2.tf) after the
# file provisioners have staged everything this script needs under
# /home/ubuntu/stage/. Installs Cassandra (CDC-enabled), the embedded
# Debezium connector, and the Python alarm generator, then starts all three
# as systemd services.
#
# Architecture: a single native-installed Cassandra node + a standalone
# Debezium embedded-engine JVM (not Kafka Connect, not Docker), reaching
# Confluent Cloud directly over SASL_SSL.
# =============================================================================
set -euxo pipefail

STAGE=/home/ubuntu/stage
export DEBIAN_FRONTEND=noninteractive

# ---------------------------------------------------------------------------
# 1. Java 11 - required by Cassandra 4.1's packaged JVM options
#    (jvm11-server.options uses -XX:+UseConcMarkSweepGC, removed in Java 14+).
# ---------------------------------------------------------------------------
sudo apt-get update -y
sudo apt-get install -y openjdk-11-jdk curl wget gnupg apt-transport-https python3-venv \
  build-essential python3-dev libev-dev

# ---------------------------------------------------------------------------
# 2. Apache Cassandra 4.x. `apt-key` is removed on current Ubuntu releases -
#    import the repo key via the modern dearmored-keyring + signed-by form.
# ---------------------------------------------------------------------------
curl -fsSL https://downloads.apache.org/cassandra/KEYS | gpg --dearmor | sudo tee /etc/apt/trusted.gpg.d/cassandra.gpg > /dev/null
echo "deb [signed-by=/etc/apt/trusted.gpg.d/cassandra.gpg] https://debian.cassandra.apache.org 41x main" | sudo tee /etc/apt/sources.list.d/cassandra.sources.list
sudo apt-get update -y
sudo apt-get install -y cassandra

# The Debian package's postinst starts Cassandra directly, which can desync
# from systemd's own view of the service: `systemctl stop` can report success
# while the real process keeps running, making a later `systemctl start` a
# silent no-op against an already-"active" unit - so Cassandra would run its
# whole session on the unpatched default config. Stop by PID and verify it's
# actually gone before touching the config, so `start` always launches a
# fresh process against the patched cassandra.yaml.
sudo systemctl stop cassandra || true
for i in $(seq 1 30); do
  pgrep -f CassandraDaemon > /dev/null || break
  sudo pkill -f CassandraDaemon || true
  sleep 2
done
if pgrep -f CassandraDaemon > /dev/null; then
  echo "Cassandra still running after stop attempts - aborting" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 3. Python venv (producer deps + a modern cassandra-driver) and the cqlsh
#    fix, before Cassandra is started: the OS-bundled cqlsh breaks outright
#    under this AMI's system Python (ModuleNotFoundError: six.moves, then
#    asyncore removed entirely) - schema creation below needs a working
#    cqlsh. The wrapper is PATH-based so it works in every shell context,
#    including plain `ssh host "cqlsh ..."` one-liners.
# ---------------------------------------------------------------------------
python3 -m venv /home/ubuntu/venv
/home/ubuntu/venv/bin/pip install --upgrade pip
/home/ubuntu/venv/bin/pip install -r "$STAGE/producer/requirements.txt"

mkdir -p /home/ubuntu/producer
cp "$STAGE"/producer/*.py /home/ubuntu/producer/

sudo cp "$STAGE/cqlsh-wrapper" /usr/local/bin/cqlsh
sudo chmod +x /usr/local/bin/cqlsh

# ---------------------------------------------------------------------------
# 4. CDC settings. commitlog_segment_size is dropped to 2MiB (from the
#    package default of 32MiB) - segments must fill and rotate before
#    Debezium's CDC reader sees anything, and this is the dominant source of
#    end-to-end latency in this pipeline (see the parent DEMO/README.md's
#    --count / --duplicate-rate tradeoff section). Stays on loopback
#    (127.0.0.1) - single-node, and connector.properties/producer scripts
#    both already assume that address.
#
#    Note: Cassandra 4.1's packaged cassandra.yaml uses the unit-suffixed key
#    `commitlog_segment_size: 32MiB`, not the older plain-integer
#    `commitlog_segment_size_in_mb`.
# ---------------------------------------------------------------------------
CASSANDRA_YAML=/etc/cassandra/cassandra.yaml
sudo mkdir -p /var/lib/cassandra/cdc_raw /var/lib/cassandra/cdc_relocated

sudo sed -i 's/^cdc_enabled:.*/cdc_enabled: true/' "$CASSANDRA_YAML" || echo "cdc_enabled: true" | sudo tee -a "$CASSANDRA_YAML"
sudo grep -q '^cdc_raw_directory:' "$CASSANDRA_YAML" \
  && sudo sed -i "s|^cdc_raw_directory:.*|cdc_raw_directory: /var/lib/cassandra/cdc_raw|" "$CASSANDRA_YAML" \
  || echo "cdc_raw_directory: /var/lib/cassandra/cdc_raw" | sudo tee -a "$CASSANDRA_YAML"
sudo sed -i 's/^commitlog_segment_size:.*/commitlog_segment_size: 2MiB/' "$CASSANDRA_YAML" \
  || echo "commitlog_segment_size: 2MiB" | sudo tee -a "$CASSANDRA_YAML"

sudo chown -R cassandra:cassandra /var/lib/cassandra
sudo systemctl enable cassandra
sudo systemctl start cassandra

until cqlsh 127.0.0.1 -e "describe cluster" > /dev/null 2>&1; do
  echo "Waiting for Cassandra..."
  sleep 5
done

cqlsh 127.0.0.1 -f "$STAGE/schema.cql"

# Defensive check: if the stale-process race above were ever reintroduced,
# schema.cql's `WITH cdc = true` tables would get created while the node's
# own CDC support is actually still off, and Cassandra silently stores
# cdc=false on them regardless of the DDL - no error anywhere. Fail loudly
# here instead of hours downstream in Flink.
if cqlsh 127.0.0.1 -e "DESCRIBE TABLE alarms.scada_switching_alarms;" 2>/dev/null | grep -q 'cdc = false'; then
  echo "FATAL: alarms.scada_switching_alarms has cdc = false after creation - CDC will never work. cdc_enabled was not actually active on this node when schema.cql ran." >&2
  exit 1
fi

# Kafka Connect/Debezium's non-cassandra-user process needs read access to
# Cassandra's config and read/write access to commitlog/cdc_raw.
sudo chmod -R o+rX /etc/cassandra
sudo chmod -R o+rwX /var/lib/cassandra

# ---------------------------------------------------------------------------
# 5. Embedded Debezium connector
# ---------------------------------------------------------------------------
sudo mkdir -p /root/debezium-cassandra/tools
sudo cp "$STAGE/debezium-cassandra.jar" /root/debezium-cassandra/
sudo cp "$STAGE"/tools/* /root/debezium-cassandra/tools/
sudo cp "$STAGE/connector.properties" /root/debezium-cassandra/
sudo cp "$STAGE/cassandra-debezium.yaml" /root/debezium-cassandra/
sudo cp "$STAGE/start-debezium.sh" /root/debezium-cassandra/
sudo cp "$STAGE/stop_debezium.sh" /root/debezium-cassandra/
sudo chmod +x /root/debezium-cassandra/start-debezium.sh /root/debezium-cassandra/stop_debezium.sh /root/debezium-cassandra/tools/fix_stale_offset.sh
sudo mkdir -p /var/lib/debezium/offsets

# ---------------------------------------------------------------------------
# 6. systemd units + log rotation
# ---------------------------------------------------------------------------
sudo cp "$STAGE/debezium-cdc.service" /etc/systemd/system/
sudo cp "$STAGE/alarm-generator.service" /etc/systemd/system/
sudo cp "$STAGE/debezium.logrotate" /etc/logrotate.d/debezium

sudo systemctl daemon-reload
sudo systemctl enable debezium-cdc alarm-generator
sudo systemctl start debezium-cdc
# Give Debezium's EnsureTopics preflight + connector startup a head start
# before the generator begins writing - avoids an initial burst of rows
# landing before any commit-log segment has rotated at all.
sleep 20
sudo systemctl start alarm-generator

echo "Bootstrap complete."
systemctl is-active cassandra debezium-cdc alarm-generator
