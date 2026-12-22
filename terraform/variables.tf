variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "eu-central-1"
}

variable "instance_type" {
  description = "EC2 type for the single k3s node (2 GB RAM is enough for k3s and the engine)"
  type        = string
  default     = "t3.small"
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "subnet_cidr" {
  type    = string
  default = "10.20.1.0/24"
}

variable "allowed_cidr" {
  description = "Who may reach SSH, the Kubernetes API and the engine. Empty = the caller's public IP."
  type        = string
  default     = ""
}

variable "engine_node_port" {
  description = "NodePort that exposes the engine API"
  type        = number
  default     = 30080
}
