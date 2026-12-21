#!/bin/bash
cd /root/debezium-cassandra

# Ensure all required Kafka topics exist before starting the connector
# (Confluent Cloud does not auto-create topics on produce, so this connector
# has no built-in topic-creation logic; this preflight step fills that gap.)
java -cp tools:debezium-cassandra.jar EnsureTopics connector.properties
if [ $? -ne 0 ]; then
  echo "EnsureTopics failed - aborting connector startup" >&2
  exit 1
fi

exec java \
  --add-exports=java.base/jdk.internal.misc=ALL-UNNAMED \
  --add-exports=java.base/jdk.internal.ref=ALL-UNNAMED \
  --add-exports=java.base/sun.nio.ch=ALL-UNNAMED \
  --add-exports=java.management/com.sun.jmx.mbeanserver=ALL-UNNAMED \
  --add-exports=jdk.internal.jvmstat/sun.jvmstat.monitor=ALL-UNNAMED \
  --add-exports=java.base/sun.reflect.generics.reflectiveObjects=ALL-UNNAMED \
  --add-opens=java.base/java.lang=ALL-UNNAMED \
  --add-opens=java.base/java.lang.reflect=ALL-UNNAMED \
  --add-opens=java.base/java.io=ALL-UNNAMED \
  --add-opens=java.base/java.net=ALL-UNNAMED \
  --add-opens=java.base/java.nio=ALL-UNNAMED \
  --add-opens=java.base/java.util=ALL-UNNAMED \
  --add-opens=java.base/java.util.concurrent=ALL-UNNAMED \
  --add-opens=java.base/java.util.concurrent.atomic=ALL-UNNAMED \
  --add-opens=java.base/sun.nio.ch=ALL-UNNAMED \
  --add-opens=java.base/sun.nio.cs=ALL-UNNAMED \
  --add-opens=java.base/sun.security.action=ALL-UNNAMED \
  --add-opens=java.base/sun.util.calendar=ALL-UNNAMED \
  --add-opens=java.security.jgss/sun.security.krb5=ALL-UNNAMED \
  -Dio.netty.native.workdir=/var/tmp \
  -Djna.tmpdir=/var/tmp \
  -Dcassandra.storagedir=/var/lib/cassandra \
  -jar debezium-cassandra.jar connector.properties
