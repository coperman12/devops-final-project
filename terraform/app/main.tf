# Single-node Kubernetes (k3s) host for the SeyoAWE engine, created by the
# CD pipeline inside the network of the bootstrap stack.
#   * SSH only from the Jenkins server (security group reference)
#   * engine API and Kubernetes API from Jenkins and the admin CIDR
#   * IAM role seyoawe-node (bootstrap stack): Bedrock access for the RAG assistant

data "aws_vpc" "main" {
  tags = { Name = "seyoawe-vpc" }
}

data "aws_subnet" "public" {
  vpc_id = data.aws_vpc.main.id
  tags   = { Name = "seyoawe-public" }
}

data "aws_security_group" "jenkins" {
  vpc_id = data.aws_vpc.main.id
  name   = "seyoawe-jenkins"
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

resource "aws_security_group" "node" {
  name        = "seyoawe-node"
  description = "k3s node: SSH from Jenkins, engine and API from Jenkins and admin"
  vpc_id      = data.aws_vpc.main.id

  ingress {
    description     = "SSH (Ansible from Jenkins)"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [data.aws_security_group.jenkins.id]
  }

  ingress {
    description     = "Kubernetes API"
    from_port       = 6443
    to_port         = 6443
    protocol        = "tcp"
    security_groups = [data.aws_security_group.jenkins.id]
    cidr_blocks     = [var.admin_cidr]
  }

  ingress {
    description     = "SeyoAWE engine API"
    from_port       = var.engine_node_port
    to_port         = var.engine_node_port
    protocol        = "tcp"
    security_groups = [data.aws_security_group.jenkins.id]
    cidr_blocks     = [var.admin_cidr]
  }

  ingress {
    description     = "Prometheus"
    from_port       = var.prometheus_node_port
    to_port         = var.prometheus_node_port
    protocol        = "tcp"
    security_groups = [data.aws_security_group.jenkins.id]
    cidr_blocks     = [var.admin_cidr]
  }

  ingress {
    description     = "Grafana"
    from_port       = var.grafana_node_port
    to_port         = var.grafana_node_port
    protocol        = "tcp"
    security_groups = [data.aws_security_group.jenkins.id]
    cidr_blocks     = [var.admin_cidr]
  }

  ingress {
    description     = "RAG assistant"
    from_port       = var.rag_node_port
    to_port         = var.rag_node_port
    protocol        = "tcp"
    security_groups = [data.aws_security_group.jenkins.id]
    cidr_blocks     = [var.admin_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Terraform generates the SSH key; the private key is kept next to the
# workspace (recreated from state if the workspace is wiped).
resource "tls_private_key" "ssh" {
  algorithm = "ED25519"
}

resource "aws_key_pair" "node" {
  key_name   = "seyoawe-node"
  public_key = tls_private_key.ssh.public_key_openssh
}

resource "local_sensitive_file" "ssh_key" {
  filename        = "${path.module}/.ssh/seyoawe-node.pem"
  content         = tls_private_key.ssh.private_key_openssh
  file_permission = "0600"
}

resource "aws_instance" "node" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.node.id]
  key_name               = aws_key_pair.node.key_name
  iam_instance_profile   = "seyoawe-node"

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
  }

  # Pods reach the instance metadata (and the role credentials) through the
  # container network, one hop more than the host: the limit must be 2.
  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  tags = { Name = "seyoawe-k3s" }
}

# Fixed public address for the engine URL (survives stop/start).
resource "aws_eip" "node" {
  instance = aws_instance.node.id
  domain   = "vpc"
  tags     = { Name = "seyoawe-k3s" }
}

# Jenkins reaches the node over the private network.
resource "local_file" "inventory" {
  filename = "${path.module}/../../ansible/inventory.ini"
  content  = <<-EOT
    [k3s]
    ${aws_instance.node.private_ip} ansible_user=ubuntu ansible_ssh_private_key_file=${abspath(local_sensitive_file.ssh_key.filename)} public_ip=${aws_eip.node.public_ip}
  EOT
}
