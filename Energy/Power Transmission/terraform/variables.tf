# =============================================================================
# Confluent Cloud
# =============================================================================

variable "confluent_cloud_api_key" {
  description = "Organization-level Confluent Cloud API key used by Terraform itself (Administration -> API keys -> My account)"
  type        = string
  sensitive   = true
}

variable "confluent_cloud_api_secret" {
  type      = string
  sensitive = true
}

variable "confluent_cloud_region" {
  description = "Confluent Cloud region for the Kafka cluster and Flink compute pool"
  type        = string
  default     = "ap-south-1"
}

variable "confluent_cloud_cloud" {
  description = "Cloud provider for the Confluent Cloud cluster/compute pool (AWS/GCP/AZURE)"
  type        = string
  default     = "AWS"
}

variable "kafka_cluster_availability" {
  description = "SINGLE_ZONE or MULTI_ZONE. SINGLE_ZONE is cheapest and fine for a demo."
  type        = string
  default     = "SINGLE_ZONE"
}

variable "flink_max_cfu" {
  description = "Max Confluent Flink Units for the compute pool. This pipeline's 7 files expand to ~25 individual statements, and most INSERTs are long-running streaming jobs that hold CFU for as long as they run (not just during submission) - 10 CFU is not enough and leaves later statements PENDING indefinitely (scaling_state=POOL_EXHAUSTED)."
  type        = number
  default     = 30
}

variable "flink_api_key_override" {
  description = "Manually-created Flink API key (see the NOTE above confluent_api_key.flink_api_key in confluent.tf) - leave blank to use the Terraform-managed key"
  type        = string
  default     = ""
  sensitive   = true
}

variable "flink_api_secret_override" {
  type      = string
  default   = ""
  sensitive = true
}

# =============================================================================
# AWS - EC2 host running Cassandra + the embedded Debezium connector
# =============================================================================

variable "aws_region" {
  description = "AWS region for the EC2 host. Should be geographically close to confluent_cloud_region to minimize producer/CDC latency (they do not need to be the literal same region/cloud - this host reaches Confluent Cloud over the public internet via SASL_SSL, not PrivateLink)."
  type        = string
  default     = "ap-south-1"
}

variable "use_default_vpc" {
  description = "true: look up and deploy into the account's default VPC/subnet (simplest, works on any fresh AWS account). false: deploy into an existing named VPC/subnet via vpc_name/subnet_name below. WARNING: a default VPC is not guaranteed to be uniformly public - this picks the first subnet aws_subnets.default returns with no routing check, and a default VPC can have subnets with no internet-gateway route, which would make every SSH provisioner attempt time out at the TCP level. Verify the chosen subnet's route table has a 0.0.0.0/0 -> igw-* route, or set this false and point at a known-public subnet instead."
  type        = bool
  default     = true
}

variable "vpc_name" {
  description = "Name tag of an existing VPC to deploy into. Only used when use_default_vpc = false."
  type        = string
  default     = ""
}

variable "subnet_name" {
  description = "Name tag of an existing subnet to deploy into. Only used when use_default_vpc = false."
  type        = string
  default     = ""
}

variable "instance_type" {
  description = "EC2 instance size for the combined Cassandra + Debezium + generator host. t3.xlarge (4 vCPU/16GB) comfortably runs both JVMs (Cassandra + the embedded Debezium engine) plus the Python generator."
  type        = string
  default     = "t3.xlarge"
}

variable "root_volume_size" {
  description = "Root EBS volume size in GB. Needs headroom for Cassandra's data/commitlog/cdc_raw directories and Debezium's log file (see the logrotate config this module installs - debezium.log has grown unbounded to 30GB+ in testing without it)."
  type        = number
  default     = 100
}

variable "key_pair_name" {
  description = "Existing EC2 key pair name for SSH access (create one in the AWS console/CLI first - Terraform does not create it)"
  type        = string
}

variable "ssh_private_key_path" {
  description = "Local path to the .pem private key matching key_pair_name - used by Terraform's provisioners to SSH in and install Cassandra/Debezium/the generator"
  type        = string
}

variable "ssh_ingress_cidr" {
  description = "CIDR allowed to SSH into the host. Restrict to your own IP (e.g. 1.2.3.4/32) outside of quick throwaway testing."
  type        = string
  default     = "0.0.0.0/0"
}

# =============================================================================
# Generator tuning (see Power Alarm Management Demo/README.md for the
# --count / --duplicate-rate tradeoff this controls)
# =============================================================================

variable "generator_count" {
  description = "Rows per burst for generate_burst_fast.py. Higher = faster CDC segment fill, higher duplicate rate within one Flink dedup window."
  type        = number
  default     = 1500
}

variable "generator_duplicate_rate" {
  description = "Target same-key-duplicate fraction per Flink dedup window for generate_burst_fast.py"
  type        = number
  default     = 0.10
}

variable "generator_interval_seconds" {
  description = "Seconds between generator bursts (--interval)"
  type        = number
  default     = 20
}
