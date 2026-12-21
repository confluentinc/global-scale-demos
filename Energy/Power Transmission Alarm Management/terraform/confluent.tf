# =============================================================================
# Confluent Cloud: environment, Kafka cluster, Flink compute pool, service
# accounts, API keys, and the minimum role bindings each principal needs.
#
# Plain public-internet SASL_SSL, no PrivateLink/Enterprise tier - this is a
# demo, not a production utility deployment.
# =============================================================================

resource "confluent_environment" "this" {
  display_name = "power-alarm-management-demo"

  stream_governance {
    package = "ESSENTIALS"
  }
}

# Auto-provisioned per environment - one exists as soon as the environment
# does, this just looks it up (needed for the dashboard's Avro deserialization
# and, in principle, by Flink itself).
data "confluent_schema_registry_cluster" "this" {
  environment {
    id = confluent_environment.this.id
  }

  depends_on = [confluent_kafka_cluster.this]
}

resource "confluent_kafka_cluster" "this" {
  display_name = "power-alarm-cluster"
  availability = var.kafka_cluster_availability
  cloud        = var.confluent_cloud_cloud
  region       = var.confluent_cloud_region

  standard {}

  environment {
    id = confluent_environment.this.id
  }
}

resource "confluent_flink_compute_pool" "this" {
  display_name = "power-alarm-flink-pool"
  cloud        = var.confluent_cloud_cloud
  region       = var.confluent_cloud_region
  max_cfu      = var.flink_max_cfu

  environment {
    id = confluent_environment.this.id
  }
}

# The Flink region data source is what exposes the Statements REST endpoint
# (flink.<region>.<cloud>.confluent.cloud) - needed by flink_statements.tf.
data "confluent_flink_region" "this" {
  cloud  = var.confluent_cloud_cloud
  region = var.confluent_cloud_region
}

# -----------------------------------------------------------------------------
# Service accounts
# -----------------------------------------------------------------------------

resource "confluent_service_account" "debezium" {
  display_name = "sa-debezium-cassandra"
  description  = "Embedded Debezium Cassandra connector on the EC2 host - publishes raw CDC events"
}

resource "confluent_service_account" "flink" {
  display_name = "sa-flink-statements"
  description  = "Runs the v2_multisource Flink SQL pipeline (dedup, rationalize, correlate, RCA)"
}

resource "confluent_service_account" "dashboard" {
  display_name = "sa-dashboard"
  description  = "Local FastAPI dashboard - read-only consumer of the pipeline's output topics"
}

# -----------------------------------------------------------------------------
# API keys
# -----------------------------------------------------------------------------

resource "confluent_api_key" "debezium_kafka_key" {
  display_name = "debezium-kafka-key"
  owner {
    id          = confluent_service_account.debezium.id
    api_version = confluent_service_account.debezium.api_version
    kind        = confluent_service_account.debezium.kind
  }
  managed_resource {
    id          = confluent_kafka_cluster.this.id
    api_version = confluent_kafka_cluster.this.api_version
    kind        = confluent_kafka_cluster.this.kind
    environment {
      id = confluent_environment.this.id
    }
  }
}

resource "confluent_api_key" "dashboard_kafka_key" {
  display_name = "dashboard-kafka-key"
  owner {
    id          = confluent_service_account.dashboard.id
    api_version = confluent_service_account.dashboard.api_version
    kind        = confluent_service_account.dashboard.kind
  }
  managed_resource {
    id          = confluent_kafka_cluster.this.id
    api_version = confluent_kafka_cluster.this.api_version
    kind        = confluent_kafka_cluster.this.kind
    environment {
      id = confluent_environment.this.id
    }
  }
}

resource "confluent_api_key" "dashboard_sr_key" {
  display_name = "dashboard-schema-registry-key"
  owner {
    id          = confluent_service_account.dashboard.id
    api_version = confluent_service_account.dashboard.api_version
    kind        = confluent_service_account.dashboard.kind
  }
  managed_resource {
    id          = data.confluent_schema_registry_cluster.this.id
    api_version = data.confluent_schema_registry_cluster.this.api_version
    kind        = data.confluent_schema_registry_cluster.this.kind
    environment {
      id = confluent_environment.this.id
    }
  }
}

# Flink Statement submission authenticates against the Flink REST endpoint
# using an API key scoped to the Flink region, not the Kafka cluster. If this
# resource ever fails on a future provider version, comment it out (and its
# `depends_on` in flink_statements.tf), create the key manually instead
# (`confluent api-key create --service-account <flink SA id> --resource
# <flink-region-id, from 'confluent flink region list'>`), and pass it via
# -var flink_api_key_override=... / -var flink_api_secret_override=...
resource "confluent_api_key" "flink_api_key" {
  display_name = "flink-statements-api-key"
  owner {
    id          = confluent_service_account.flink.id
    api_version = confluent_service_account.flink.api_version
    kind        = confluent_service_account.flink.kind
  }
  managed_resource {
    id          = data.confluent_flink_region.this.id
    api_version = data.confluent_flink_region.this.api_version
    kind        = data.confluent_flink_region.this.kind
    environment {
      id = confluent_environment.this.id
    }
  }
}

# -----------------------------------------------------------------------------
# Role bindings
# -----------------------------------------------------------------------------

# Debezium: owns everything under the cdc.alarms.* prefix it auto-creates
# (topic.prefix=cdc in connector.properties -> cdc.alarms.<table_name>).
resource "confluent_role_binding" "debezium_topic_owner" {
  principal   = "User:${confluent_service_account.debezium.id}"
  role_name   = "ResourceOwner"
  crn_pattern = "${confluent_kafka_cluster.this.rbac_crn}/kafka=${confluent_kafka_cluster.this.id}/topic=cdc.alarms.*"
}

# Flink: broad data-plane rights on this cluster. The v2_multisource pipeline
# creates well over a dozen topics (per-domain clean/dedup tables, the
# normalized/correlated/critical/RCA/analytics outputs); enumerating each one
# individually is unnecessary ceremony for a single-cluster demo environment -
# narrow this to per-topic ResourceOwner bindings before reusing this module
# against a shared/production cluster.
resource "confluent_role_binding" "flink_cluster_admin" {
  principal   = "User:${confluent_service_account.flink.id}"
  role_name   = "CloudClusterAdmin"
  crn_pattern = confluent_kafka_cluster.this.rbac_crn
}

resource "confluent_role_binding" "flink_environment_developer" {
  principal   = "User:${confluent_service_account.flink.id}"
  role_name   = "FlinkDeveloper"
  crn_pattern = confluent_environment.this.resource_name
}

# CloudClusterAdmin on the Kafka cluster is not enough on its own: every
# downstream table beyond the raw cdc.alarms.* topics (scada_alarms_clean,
# normalized_alarms, etc.) uses Confluent Cloud Flink's default Avro format,
# so Flink also needs its own rights on Schema Registry to register/read
# those subjects.
resource "confluent_role_binding" "flink_schema_registry" {
  principal   = "User:${confluent_service_account.flink.id}"
  role_name   = "ResourceOwner"
  crn_pattern = "${data.confluent_schema_registry_cluster.this.resource_name}/subject=*"
}

# Dashboard: read-only.
resource "confluent_role_binding" "dashboard_read" {
  principal   = "User:${confluent_service_account.dashboard.id}"
  role_name   = "DeveloperRead"
  crn_pattern = "${confluent_kafka_cluster.this.rbac_crn}/kafka=${confluent_kafka_cluster.this.id}/topic=*"
}

# The dashboard needs Schema Registry read rights too, same as the Flink SA
# above - every topic it consumes is Avro-encoded. Without this it fails to
# decode every message (403, SR code 40301) silently: the dashboard still
# reports mode:"live" and HTTP 200, since the decode failure is caught
# per-message and only visible in its own log.
resource "confluent_role_binding" "dashboard_schema_registry" {
  principal   = "User:${confluent_service_account.dashboard.id}"
  role_name   = "DeveloperRead"
  crn_pattern = "${data.confluent_schema_registry_cluster.this.resource_name}/subject=*"
}

resource "confluent_role_binding" "dashboard_consumer_group" {
  principal   = "User:${confluent_service_account.dashboard.id}"
  role_name   = "DeveloperRead"
  crn_pattern = "${confluent_kafka_cluster.this.rbac_crn}/kafka=${confluent_kafka_cluster.this.id}/group=*"
}
