provider "aws" {
  region = var.aws_region
}

# Organization-level Confluent Cloud API key/secret (create one at
# https://confluent.cloud -> Administration -> API keys -> "+ Add API key"
# -> "My account", scope "Cloud resource management"). This is distinct from
# the per-cluster/per-service-account Kafka API keys this module creates for
# you below.
provider "confluent" {
  cloud_api_key    = var.confluent_cloud_api_key
  cloud_api_secret = var.confluent_cloud_api_secret
}
