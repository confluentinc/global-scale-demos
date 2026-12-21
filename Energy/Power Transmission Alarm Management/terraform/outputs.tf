output "ec2_public_ip" {
  value = aws_instance.host.public_ip
}

output "ec2_ssh_command" {
  value = "ssh -i ${var.ssh_private_key_path} ubuntu@${aws_instance.host.public_ip}"
}

output "confluent_environment_id" {
  value = confluent_environment.this.id
}

output "confluent_kafka_cluster_id" {
  value = confluent_kafka_cluster.this.id
}

output "kafka_bootstrap_endpoint" {
  value = confluent_kafka_cluster.this.bootstrap_endpoint
}

output "flink_compute_pool_id" {
  value = confluent_flink_compute_pool.this.id
}

output "schema_registry_url" {
  value = data.confluent_schema_registry_cluster.this.rest_endpoint
}

# --- Feed these four straight into dashboard/.env (see ../README.md) ---
output "dashboard_kafka_api_key" {
  value     = confluent_api_key.dashboard_kafka_key.id
  sensitive = true
}

output "dashboard_kafka_api_secret" {
  value     = confluent_api_key.dashboard_kafka_key.secret
  sensitive = true
}

output "dashboard_schema_registry_api_key" {
  value     = confluent_api_key.dashboard_sr_key.id
  sensitive = true
}

output "dashboard_schema_registry_api_secret" {
  value     = confluent_api_key.dashboard_sr_key.secret
  sensitive = true
}
