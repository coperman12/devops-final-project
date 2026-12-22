terraform {
  required_version = ">= 1.10"

  # The bootstrap stack creates the S3 state bucket itself, so its own state
  # stays local on the machine that runs scripts/bootstrap.sh.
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
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = "seyoawe"
      Stack     = "bootstrap"
      ManagedBy = "terraform"
    }
  }
}
