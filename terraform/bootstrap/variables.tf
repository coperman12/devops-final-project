variable "aws_region" {
  type    = string
  default = "eu-central-1"
}

variable "jenkins_instance_type" {
  description = "Jenkins builds images, so it gets 4 GB (free tier eligible)"
  type        = string
  default     = "c7i-flex.large"
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "subnet_cidr" {
  type    = string
  default = "10.20.1.0/24"
}

variable "admin_cidr" {
  description = "Who may open Jenkins and the engine. Empty = the caller's public IP."
  type        = string
  default     = ""
}

variable "rag_inference_profiles" {
  description = "Bedrock inference profiles the RAG assistant may call (the model is chosen in ansible/site.yml)"
  type        = list(string)
  default = [
    "eu.amazon.nova-2-lite-v1:0",
    "eu.anthropic.claude-haiku-4-5-20251001-v1:0",
  ]
}

variable "rag_embedding_model" {
  description = "Bedrock embedding model of the RAG assistant"
  type        = string
  default     = "amazon.titan-embed-text-v2:0"
}
