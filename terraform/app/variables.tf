variable "aws_region" {
  type    = string
  default = "eu-central-1"
}

variable "instance_type" {
  description = "EC2 type for the single k3s node (2 GB RAM is enough for k3s and the engine)"
  type        = string
  default     = "t3.small"
}

variable "admin_cidr" {
  description = "Who may reach the engine and the Kubernetes API from outside (set by Jenkins)"
  type        = string
}

variable "engine_node_port" {
  description = "NodePort that exposes the engine API"
  type        = number
  default     = 30080
}

variable "prometheus_node_port" {
  description = "NodePort that exposes Prometheus"
  type        = number
  default     = 30090
}

variable "grafana_node_port" {
  description = "NodePort that exposes Grafana"
  type        = number
  default     = 30300
}

variable "rag_node_port" {
  description = "NodePort that exposes the RAG assistant"
  type        = number
  default     = 30400
}
