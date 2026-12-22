terraform {
  required_version = ">= 1.6"

  # State stays local. The CD pipeline points it at a persistent path in
  # the Jenkins home with -backend-config (an S3 backend would replace this
  # in a shared setup).
  backend "local" {}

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
    http = {
      source  = "hashicorp/http"
      version = "~> 3.4"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "seyoawe"
      ManagedBy = "terraform"
    }
  }
}
