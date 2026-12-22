terraform {
  required_version = ">= 1.10"

  # State lives in the S3 bucket created by the bootstrap stack. The CD
  # pipeline passes bucket, key and region with -backend-config.
  backend "s3" {}

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "seyoawe"
      Stack     = "app"
      ManagedBy = "terraform"
    }
  }
}
