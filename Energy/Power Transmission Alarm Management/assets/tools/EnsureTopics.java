import org.apache.kafka.clients.admin.AdminClient;
import org.apache.kafka.clients.admin.AdminClientConfig;
import org.apache.kafka.clients.admin.NewTopic;
import org.apache.kafka.clients.admin.CreateTopicsResult;

import java.io.FileInputStream;
import java.util.*;
import java.util.concurrent.ExecutionException;

public class EnsureTopics {

    // keyspace.table pairs that are CDC-enabled in this demo (power alarm pipeline)
    private static final String[][] TABLES = {
        {"alarms", "scada_switching_alarms"},
        {"alarms", "protection_fault_events"},
        {"alarms", "plant_process_alarms"}
    };

    public static void main(String[] args) throws Exception {
        String propsPath = args.length > 0 ? args[0] : "connector.properties";
        Properties connectorProps = new Properties();
        try (FileInputStream fis = new FileInputStream(propsPath)) {
            connectorProps.load(fis);
        }

        String prefix = connectorProps.getProperty("topic.prefix", "cassandra_cdc");

        Properties adminProps = new Properties();
        adminProps.put(AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG,
                connectorProps.getProperty("kafka.admin.bootstrap.servers"));
        adminProps.put("security.protocol", connectorProps.getProperty("kafka.admin.security.protocol"));
        adminProps.put("sasl.mechanism", connectorProps.getProperty("kafka.admin.sasl.mechanism"));
        adminProps.put("sasl.jaas.config", connectorProps.getProperty("kafka.admin.sasl.jaas.config"));

        int numPartitions = Integer.parseInt(System.getProperty("ensure.topics.partitions", "6"));
        short replicationFactor = Short.parseShort(System.getProperty("ensure.topics.rf", "3"));

        List<String> desired = new ArrayList<>();
        for (String[] kt : TABLES) {
            desired.add(prefix + "." + kt[0] + "." + kt[1]);
        }

        try (AdminClient admin = AdminClient.create(adminProps)) {
            Set<String> existing = admin.listTopics().names().get();

            List<NewTopic> toCreate = new ArrayList<>();
            for (String topic : desired) {
                if (existing.contains(topic)) {
                    System.out.println("[ensure-topics] EXISTS: " + topic);
                } else {
                    System.out.println("[ensure-topics] MISSING, will create: " + topic);
                    toCreate.add(new NewTopic(topic, numPartitions, replicationFactor));
                }
            }

            if (toCreate.isEmpty()) {
                System.out.println("[ensure-topics] All required topics already exist.");
                return;
            }

            CreateTopicsResult result = admin.createTopics(toCreate);
            for (Map.Entry<String, org.apache.kafka.common.KafkaFuture<Void>> entry : result.values().entrySet()) {
                try {
                    entry.getValue().get();
                    System.out.println("[ensure-topics] CREATED: " + entry.getKey());
                } catch (ExecutionException e) {
                    System.out.println("[ensure-topics] FAILED to create " + entry.getKey() + ": " + e.getCause());
                    throw e;
                }
            }
        }
    }
}
