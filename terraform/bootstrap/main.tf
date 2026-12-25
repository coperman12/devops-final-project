# Platform stack, created once from a workstation (scripts/bootstrap.sh):
#   * VPC with one public subnet, shared with the app stack
#   * S3 bucket for the app stack's Terraform state
#   * Jenkins server with an IAM role (no static AWS keys in Jenkins)
#   * Jenkins admin password in SSM Parameter Store

data "aws_caller_identity" "current" {}

data "http" "my_ip" {
  url = "https://checkip.amazonaws.com"
}

# Source addresses of GitHub webhooks (IPv4 only; the subnet has no IPv6).
data "http" "github_meta" {
  url = "https://api.github.com/meta"
}

locals {
  github_hook_cidrs = [for c in jsondecode(data.http.github_meta.response_body).hooks : c if !strcontains(c, ":")]
  admin_cidr        = var.admin_cidr != "" ? var.admin_cidr : "${chomp(data.http.my_ip.response_body)}/32"
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

# --- network ---------------------------------------------------------------

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_hostnames = true
  tags                 = { Name = "seyoawe-vpc" }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
  tags   = { Name = "seyoawe-igw" }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = var.subnet_cidr
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true
  tags                    = { Name = "seyoawe-public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "seyoawe-public" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# --- Terraform state bucket for the app stack ------------------------------

resource "aws_s3_bucket" "tfstate" {
  bucket        = "seyoawe-tfstate-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# --- Jenkins IAM role ------------------------------------------------------

resource "aws_iam_role" "jenkins" {
  name = "seyoawe-jenkins"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# The CD pipeline creates and destroys the k3s node (EC2, security groups, key pairs).
resource "aws_iam_role_policy_attachment" "jenkins_ec2" {
  role       = aws_iam_role.jenkins.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2FullAccess"
}

resource "aws_iam_role_policy" "jenkins_tfstate" {
  name = "tfstate"
  role = aws_iam_role.jenkins.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = aws_s3_bucket.tfstate.arn
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.tfstate.arn}/*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "jenkins" {
  name = "seyoawe-jenkins"
  role = aws_iam_role.jenkins.name
}

# --- k3s node IAM role ----------------------------------------------------
# The node's pods reach Amazon Bedrock through this role (the RAG assistant),
# so no AWS keys are stored in the cluster. It is created here, by the
# workstation, so Jenkins only needs to pass it to the node, not create IAM.

resource "aws_iam_role" "node" {
  name = "seyoawe-node"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Invoke only the models the assistant uses. A cross-region inference profile
# may route a request to any region of the profile, hence the wildcard region
# on the foundation models behind it.
resource "aws_iam_role_policy" "node_bedrock" {
  name = "bedrock-invoke"
  role = aws_iam_role.node.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["bedrock:InvokeModel"]
      Resource = concat(
        [for p in var.rag_inference_profiles :
        "arn:aws:bedrock:${var.aws_region}:${data.aws_caller_identity.current.account_id}:inference-profile/${p}"],
        [for p in var.rag_inference_profiles :
        "arn:aws:bedrock:*::foundation-model/${replace(p, "/^[a-z]+\\./", "")}"],
        ["arn:aws:bedrock:${var.aws_region}::foundation-model/${var.rag_embedding_model}"]
      )
    }]
  })
}

resource "aws_iam_instance_profile" "node" {
  name = "seyoawe-node"
  role = aws_iam_role.node.name
}

# Jenkins (Terraform in the CD pipeline) attaches the node role to the instance.
resource "aws_iam_role_policy" "jenkins_pass_node_role" {
  name = "pass-node-role"
  role = aws_iam_role.jenkins.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["iam:PassRole", "iam:GetRole", "iam:GetInstanceProfile"]
      Resource = [aws_iam_role.node.arn, aws_iam_instance_profile.node.arn]
    }]
  })
}

# --- Jenkins admin password ------------------------------------------------

resource "random_password" "jenkins_admin" {
  length  = 24
  special = false
}

resource "aws_ssm_parameter" "jenkins_admin" {
  name  = "/seyoawe/jenkins/admin-password"
  type  = "SecureString"
  value = random_password.jenkins_admin.result
}

# --- Jenkins server --------------------------------------------------------

resource "aws_security_group" "jenkins" {
  name        = "seyoawe-jenkins"
  description = "Jenkins UI and SSH for the admin"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "SSH (Ansible from the workstation)"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [local.admin_cidr]
  }

  ingress {
    description = "Jenkins UI"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = [local.admin_cidr]
  }

  ingress {
    description = "GitHub push webhooks"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = local.github_hook_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "tls_private_key" "jenkins" {
  algorithm = "ED25519"
}

resource "aws_key_pair" "jenkins" {
  key_name   = "seyoawe-jenkins"
  public_key = tls_private_key.jenkins.public_key_openssh
}

resource "local_sensitive_file" "jenkins_key" {
  filename        = "${path.module}/.ssh/seyoawe-jenkins.pem"
  content         = tls_private_key.jenkins.private_key_openssh
  file_permission = "0600"
}

resource "aws_instance" "jenkins" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.jenkins_instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.jenkins.id]
  key_name               = aws_key_pair.jenkins.key_name
  iam_instance_profile   = aws_iam_instance_profile.jenkins.name

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  metadata_options {
    http_tokens = "required"
    # Hop limit 2 lets the Jenkins container reach the instance role credentials.
    http_put_response_hop_limit = 2
  }

  tags = { Name = "seyoawe-jenkins" }
}

# Fixed address: the Jenkins URL survives stopping and starting the instance.
resource "aws_eip" "jenkins" {
  instance = aws_instance.jenkins.id
  domain   = "vpc"
  tags     = { Name = "seyoawe-jenkins" }
}

resource "local_file" "inventory" {
  filename = "${path.module}/../../ansible/jenkins_inventory.ini"
  content  = <<-EOT
    [jenkins]
    ${aws_eip.jenkins.public_ip} ansible_user=ubuntu ansible_ssh_private_key_file=${abspath(local_sensitive_file.jenkins_key.filename)}
  EOT
}
