#!/usr/bin/env bash
# Downloads the Debezium Cassandra 4 connector (fat jar) from Maven Central into assets/
# as debezium-cassandra.jar, which terraform/ec2.tf uploads to the EC2 host.
set -euo pipefail

VERSION="2.5.4.Final"
NAME="debezium-connector-cassandra-4-${VERSION}-jar-with-dependencies.jar"
BASE="https://repo1.maven.org/maven2/io/debezium/debezium-connector-cassandra-4/${VERSION}"
DEST="$(cd "$(dirname "$0")" && pwd)/debezium-cassandra.jar"

curl -fL --retry 3 -o "$DEST" "${BASE}/${NAME}"

expected="$(curl -fsS "${BASE}/${NAME}.sha1")"
actual="$( (shasum -a 1 "$DEST" 2>/dev/null || sha1sum "$DEST") | cut -d' ' -f1)"
if [ "$expected" != "$actual" ]; then
  echo "Checksum mismatch: expected $expected, got $actual" >&2
  rm -f "$DEST"
  exit 1
fi
echo "OK: $DEST ($(du -h "$DEST" | cut -f1), sha1 $actual)"
