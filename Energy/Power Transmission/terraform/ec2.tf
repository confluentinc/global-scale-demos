# =============================================================================
# EC2 host: Cassandra (CDC-enabled) + the embedded Debezium connector + the
# Python alarm generator, all three as systemd services.
# =============================================================================

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-*-amd64-server-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

data "aws_vpc" "default" {
  count   = var.use_default_vpc ? 1 : 0
  default = true
}

data "aws_vpc" "named" {
  count = var.use_default_vpc ? 0 : 1
  filter {
    name   = "tag:Name"
    values = [var.vpc_name]
  }
}

data "aws_subnets" "default" {
  count = var.use_default_vpc ? 1 : 0
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default[0].id]
  }
}

data "aws_subnet" "named" {
  count = var.use_default_vpc ? 0 : 1
  filter {
    name   = "tag:Name"
    values = [var.subnet_name]
  }
}

locals {
  vpc_id    = var.use_default_vpc ? data.aws_vpc.default[0].id : data.aws_vpc.named[0].id
  subnet_id = var.use_default_vpc ? data.aws_subnets.default[0].ids[0] : data.aws_subnet.named[0].id
}

resource "aws_security_group" "host" {
  name        = "power-alarm-demo-host-sg"
  description = "Power Alarm Management Demo host - SSH only. Cassandra/Debezium both bind 127.0.0.1; Confluent Cloud is reached outbound over SASL_SSL, no inbound Kafka ports needed."
  vpc_id      = local.vpc_id

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.ssh_ingress_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "power-alarm-demo-host-sg" }
}

resource "aws_instance" "host" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = local.subnet_id
  vpc_security_group_ids      = [aws_security_group.host.id]
  key_name                    = var.key_pair_name
  associate_public_ip_address = true

  root_block_device {
    volume_size = var.root_volume_size
    volume_type = "gp3"
  }

  tags = { Name = "power-alarm-management-demo" }

  # data.aws_ami.ubuntu uses most_recent = true, which is only safe for the
  # very first apply: `ami` is an immutable, replacement-forcing attribute,
  # so a newer AMI appearing between applies would otherwise destroy and
  # recreate the whole instance. Freeze whatever AMI this instance was
  # actually created with; delete this block deliberately if you want to
  # roll the host onto a newer AMI on purpose.
  lifecycle {
    ignore_changes = [ami]
  }

  connection {
    type        = "ssh"
    user        = "ubuntu"
    host        = self.public_ip
    private_key = file(var.ssh_private_key_path)
    timeout     = "5m"
  }

  provisioner "remote-exec" {
    inline = ["mkdir -p /home/ubuntu/stage/producer /home/ubuntu/stage/tools"]
  }

  provisioner "file" {
    source      = "${path.module}/../cassandra/schema.cql"
    destination = "/home/ubuntu/stage/schema.cql"
  }

  provisioner "file" {
    source      = "${path.module}/../producer/"
    destination = "/home/ubuntu/stage/producer"
  }

  provisioner "file" {
    source      = "${path.module}/../assets/debezium-cassandra.jar"
    destination = "/home/ubuntu/stage/debezium-cassandra.jar"
  }

  provisioner "file" {
    source      = "${path.module}/../assets/tools/"
    destination = "/home/ubuntu/stage/tools"
  }

  provisioner "file" {
    content = templatefile("${path.module}/../scripts/connector.properties.tpl", {
      kafka_bootstrap  = confluent_kafka_cluster.this.bootstrap_endpoint
      kafka_api_key    = confluent_api_key.debezium_kafka_key.id
      kafka_api_secret = confluent_api_key.debezium_kafka_key.secret
    })
    destination = "/home/ubuntu/stage/connector.properties"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/cassandra-debezium.yaml"
    destination = "/home/ubuntu/stage/cassandra-debezium.yaml"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/start-debezium.sh"
    destination = "/home/ubuntu/stage/start-debezium.sh"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/stop_debezium.sh"
    destination = "/home/ubuntu/stage/stop_debezium.sh"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/cqlsh-wrapper"
    destination = "/home/ubuntu/stage/cqlsh-wrapper"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/systemd/debezium-cdc.service"
    destination = "/home/ubuntu/stage/debezium-cdc.service"
  }

  provisioner "file" {
    content = templatefile("${path.module}/../scripts/systemd/alarm-generator.service.tpl", {
      generator_count            = var.generator_count
      generator_duplicate_rate   = var.generator_duplicate_rate
      generator_interval_seconds = var.generator_interval_seconds
    })
    destination = "/home/ubuntu/stage/alarm-generator.service"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/debezium.logrotate"
    destination = "/home/ubuntu/stage/debezium.logrotate"
  }

  provisioner "file" {
    source      = "${path.module}/../scripts/install.sh"
    destination = "/home/ubuntu/stage/install.sh"
  }

  provisioner "remote-exec" {
    inline = [
      "chmod +x /home/ubuntu/stage/install.sh",
      "/home/ubuntu/stage/install.sh",
    ]
  }

  depends_on = [
    confluent_kafka_cluster.this,
    confluent_api_key.debezium_kafka_key,
    confluent_role_binding.debezium_topic_owner,
  ]
}
