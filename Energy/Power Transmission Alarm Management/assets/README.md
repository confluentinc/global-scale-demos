# assets/

`debezium-cassandra.jar` (~77 MB) is **not** committed: it exceeds GitHub's file-size limits
(25 MB via the web UI, 100 MB via git). It is the unmodified Debezium Connector for Cassandra 4
`2.5.4.Final` fat jar (`jar-with-dependencies`) from Maven Central.

Download it before running `terraform apply`:

    ./assets/download-jar.sh

This fetches it into `assets/debezium-cassandra.jar` and verifies the SHA-1 against Maven Central.
`terraform/ec2.tf` uploads it to the EC2 host and `scripts/start-debezium.sh` runs it.

Manual alternative:

    curl -fL -o assets/debezium-cassandra.jar \
      https://repo1.maven.org/maven2/io/debezium/debezium-connector-cassandra-4/2.5.4.Final/debezium-connector-cassandra-4-2.5.4.Final-jar-with-dependencies.jar

`tools/EnsureTopics.java` is the preflight topic-creation helper; compile it against the jar:

    javac -cp assets/debezium-cassandra.jar -d assets/tools assets/tools/EnsureTopics.java
