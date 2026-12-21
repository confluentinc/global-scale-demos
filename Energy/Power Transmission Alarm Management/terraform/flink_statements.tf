# Runs flink/submit_statements.py once the environment, cluster, compute
# pool, and EC2 host (source of the CDC topics the pipeline reads) all exist.
# If confluent_api_key.flink_api_key ever fails to create on a future
# provider version, set flink_api_key_override/flink_api_secret_override
# instead (see the comment above that resource in confluent.tf).

data "confluent_organization" "this" {}

locals {
  flink_api_key    = var.flink_api_key_override != "" ? var.flink_api_key_override : confluent_api_key.flink_api_key.id
  flink_api_secret = var.flink_api_secret_override != "" ? var.flink_api_secret_override : confluent_api_key.flink_api_key.secret
  sql_files = [
    "01b_cdc_to_avro.sql",
    "02_deduplication.sql",
    "03_rules_table_and_rationalization.sql",
    "03b_rules_seed.sql", # the 185-row rule set - 03's own file only has a
    # placeholder comment where this belongs (see its header). Must run
    # before 04/05 start consuming meaningfully: the rationalization join is
    # an event-time temporal join (FOR SYSTEM_TIME AS OF d.event_ts), so any
    # alarm whose event_ts predates this seed landing correctly finds no
    # rule version to join against and is dropped, by design.
    "04_normalize_union.sql",
    "05_cross_source_correlation_rca.sql",
    "06_ai_rca_narrative.sql",
    "07_dashboard_analytics.sql",
  ]
}

resource "null_resource" "deploy_flink_pipeline" {
  triggers = {
    sql_hash     = sha256(join("", [for f in local.sql_files : filesha256("${path.module}/../flink/sql/${f}")]))
    compute_pool = confluent_flink_compute_pool.this.id
    ec2_ready    = aws_instance.host.id
  }

  provisioner "local-exec" {
    command     = "python3 submit_statements.py ${join(" ", [for f in local.sql_files : "sql/${f}"])}"
    working_dir = "${path.module}/../flink"
    environment = {
      FLINK_API_KEY         = local.flink_api_key
      FLINK_API_SECRET      = local.flink_api_secret
      FLINK_REST_ENDPOINT   = data.confluent_flink_region.this.rest_endpoint
      FLINK_ORG_ID          = data.confluent_organization.this.id
      FLINK_ENV_ID          = confluent_environment.this.id
      FLINK_COMPUTE_POOL_ID = confluent_flink_compute_pool.this.id
      FLINK_CATALOG         = confluent_environment.this.display_name
      FLINK_DATABASE        = confluent_kafka_cluster.this.display_name
    }
  }

  depends_on = [
    confluent_flink_compute_pool.this,
    confluent_role_binding.flink_cluster_admin,
    confluent_role_binding.flink_environment_developer,
    confluent_role_binding.flink_schema_registry,
    confluent_api_key.flink_api_key,
    aws_instance.host,
  ]
}
